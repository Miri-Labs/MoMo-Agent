"""HealthKit v2 modality ingestor: publishes sleep, workouts, and daily summaries into StreamStore."""
from __future__ import annotations

from collections import defaultdict
import datetime as _dt
from typing import Any
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from stream_store import StreamEventWrite, StreamStore

HEALTH_ROUTING_FLAGS = frozenset({"situational", "dream"})


def _resolve_tz(zone_name: str) -> _dt.tzinfo:
    try:
        return ZoneInfo(zone_name)
    except (ZoneInfoNotFoundError, ValueError):
        return _dt.timezone.utc


def _tz_offset(tz: _dt.tzinfo, ts: float) -> int | None:
    off = _dt.datetime.fromtimestamp(ts, tz).utcoffset()
    return int(off.total_seconds()) if off is not None else None


def publish_health_snapshot(
    stream_store: StreamStore,
    snapshot: dict[str, Any],
) -> list[tuple[str, int, str]]:
    """Expand sleep sessions, workouts, and daily health summaries into StreamEvents."""
    device_id = str(snapshot.get("device_id") or "")
    state = str(snapshot.get("state") or "")
    zone_name = str(snapshot.get("timezone") or "UTC")
    tz = _resolve_tz(zone_name)
    origin_prefix = f"momoagent://health/{device_id}/"
    latest_vitals: dict[str, dict[str, Any]] = {}
    if state == "enabled":
        for obs in sorted(snapshot.get("observations") or [], key=lambda o: (float(o["end"]), float(o["start"]))):
            metric = str(obs.get("metric") or "")
            if metric in (
                "heart_rate", "resting_heart_rate", "hrv_sdnn", "oxygen_saturation",
                "respiratory_rate", "wrist_temperature", "vo2_max",
                "environmental_audio_exposure", "headphone_audio_exposure", "steps",
            ):
                latest_vitals[metric] = {
                    "value": obs["value"],
                    "unit": obs["unit"],
                    "start": float(obs["start"]),
                    "end": float(obs["end"]),
                    "source_name": str(obs.get("source_name") or ""),
                }
    stream_store.update_meta_dict(
        "snapshot_meta:health",
        device_id,
        {
            "device_id": device_id,
            "revision": int(snapshot.get("revision") or 1),
            "state": state,
            "observed_at": float(snapshot.get("observed_at") or 0.0),
            "window_start": float(snapshot.get("window_start") or 0.0),
            "window_end": float(snapshot.get("window_end") or 0.0),
            "timezone": zone_name,
            "latest_vitals": latest_vitals,
        },
    )

    if state == "disabled":
        stream_store.soft_delete_by_origin_prefix(origin_prefix, modality="health")
        return []
    if state != "enabled":
        return []

    events: list[StreamEventWrite] = []

    for slp in snapshot.get("sleep_sessions") or []:
        sid = str(slp["id"])
        s_ts = float(slp["start"])
        e_ts = max(s_ts, float(slp["end"]))
        asleep_h = round(float(slp.get("asleep_seconds") or 0.0) / 3600.0, 2)
        deep_h = round(float(slp.get("deep_seconds") or 0.0) / 3600.0, 2)
        rem_h = round(float(slp.get("rem_seconds") or 0.0) / 3600.0, 2)
        core_h = round(float(slp.get("core_seconds") or 0.0) / 3600.0, 2)
        bed_hm = _dt.datetime.fromtimestamp(s_ts, tz).strftime("%H:%M")
        wake_hm = _dt.datetime.fromtimestamp(e_ts, tz).strftime("%H:%M")
        events.append(
            StreamEventWrite(
                id=f"health:{device_id}:sleep:{sid}",
                modality="health",
                channel="ios_healthkit",
                device_id=device_id,
                start_at=s_ts,
                end_at=e_ts,
                timezone_offset=_tz_offset(tz, e_ts),
                boundary_complete=True,
                title=f"睡眠 {asleep_h}h（{bed_hm}–{wake_hm}）",
                text=f"睡眠 {asleep_h} 小时（入睡 {bed_hm}，醒来 {wake_hm}；深睡 {deep_h}h，REM {rem_h}h，核心 {core_h}h）",
                tags=("health", "sleep"),
                facets={
                    "subkind": "sleep",
                    "sleep_id": sid,
                    "asleep_hours": asleep_h,
                    "in_bed_hours": round(float(slp.get("in_bed_seconds") or 0.0) / 3600.0, 2),
                    "deep_hours": deep_h,
                    "core_hours": core_h,
                    "rem_hours": rem_h,
                    "awake_hours": round(float(slp.get("awake_seconds") or 0.0) / 3600.0, 2),
                    "source_name": str(slp.get("source_name") or ""),
                    "timezone": zone_name,
                },
                origin_ref=f"{origin_prefix}sleep/{sid}",
                trust_level="observed_ambient",
                egress_policy="cloud_ok",
                routing_flags=HEALTH_ROUTING_FLAGS,
            )
        )

    for wk in snapshot.get("workouts") or []:
        wid = str(wk["id"])
        s_ts = float(wk["start"])
        e_ts = max(s_ts, float(wk["end"]))
        act_type = str(wk.get("activity_type") or "workout")
        dur_min = round(float(wk.get("duration_seconds") or (e_ts - s_ts)) / 60.0, 1)
        kcal = wk.get("active_energy_kcal")
        dist = wk.get("distance_meters")
        parts = [f"运动 {act_type} {dur_min} 分钟"]
        if kcal is not None:
            parts.append(f"{round(float(kcal))} kcal")
        if dist is not None and float(dist) > 0:
            parts.append(f"{round(float(dist) / 1000.0, 2)} km")
        events.append(
            StreamEventWrite(
                id=f"health:{device_id}:workout:{wid}",
                modality="health",
                channel="ios_healthkit",
                device_id=device_id,
                start_at=s_ts,
                end_at=e_ts,
                timezone_offset=_tz_offset(tz, s_ts),
                boundary_complete=True,
                title=f"运动 · {act_type}（{dur_min}m）",
                text="，".join(parts),
                tags=("health", "workout", act_type),
                facets={
                    "subkind": "workout",
                    "workout_id": wid,
                    "activity_type": act_type,
                    "duration_minutes": dur_min,
                    "active_energy_kcal": kcal,
                    "distance_meters": dist,
                    "source_name": str(wk.get("source_name") or ""),
                    "timezone": zone_name,
                },
                origin_ref=f"{origin_prefix}workout/{wid}",
                trust_level="observed_ambient",
                egress_policy="cloud_ok",
                routing_flags=HEALTH_ROUTING_FLAGS,
            )
        )

    # Aggregate daily activity rings, steps, and recovery baselines (never emit raw per-minute HR points).
    day_metrics: dict[str, dict[str, Any]] = defaultdict(dict)
    for ring in snapshot.get("activity_summaries") or []:
        day = str(ring.get("date") or "")
        if day:
            day_metrics[day]["activity_summary"] = ring
    for obs in snapshot.get("observations") or []:
        metric = str(obs.get("metric") or "")
        if metric not in ("steps", "resting_heart_rate", "hrv_sdnn", "oxygen_saturation", "vo2_max", "wrist_temperature"):
            continue
        end_ts = float(obs["end"])
        day = _dt.datetime.fromtimestamp(end_ts, tz).strftime("%Y-%m-%d")
        prev = day_metrics[day].get(metric)
        if prev is None or end_ts >= float(prev["end"]):
            day_metrics[day][metric] = {
                "value": obs["value"],
                "unit": obs["unit"],
                "end": end_ts,
                "source_name": obs.get("source_name") or "",
            }

    for day, info in sorted(day_metrics.items()):
        try:
            day_date = _dt.date.fromisoformat(day)
        except ValueError:
            continue
        s_ts = _dt.datetime.combine(day_date, _dt.time(0, 0), tzinfo=tz).timestamp()
        e_ts = _dt.datetime.combine(day_date, _dt.time(23, 59, 59), tzinfo=tz).timestamp()
        desc: list[str] = [f"{day} 健康日汇总"]
        if "steps" in info:
            desc.append(f"步数 {int(round(float(info['steps']['value'])))}")
        if "resting_heart_rate" in info:
            desc.append(f"静息心率 {info['resting_heart_rate']['value']} bpm")
        if "hrv_sdnn" in info:
            desc.append(f"HRV {info['hrv_sdnn']['value']} ms")
        if "activity_summary" in info:
            ring = info["activity_summary"]
            if ring.get("active_energy_kcal") is not None:
                desc.append(f"活动消耗 {round(float(ring['active_energy_kcal']))} kcal")
        events.append(
            StreamEventWrite(
                id=f"health:{device_id}:daily_summary:{day}",
                modality="health",
                channel="ios_healthkit",
                device_id=device_id,
                start_at=s_ts,
                end_at=e_ts,
                timezone_offset=_tz_offset(tz, s_ts),
                boundary_complete=True,
                title=f"健康日汇总 · {day}",
                text="，".join(desc),
                tags=("health", "daily_summary"),
                facets={
                    "subkind": "daily_summary",
                    "date": day,
                    **info,
                    "timezone": zone_name,
                },
                origin_ref=f"{origin_prefix}daily_summary/{day}",
                trust_level="observed_ambient",
                egress_policy="cloud_ok",
                routing_flags=HEALTH_ROUTING_FLAGS,
            )
        )

    return stream_store.upsert_events(events)

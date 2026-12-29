"""HealthKit v2 modality ingestor & reader backed directly by StreamStore."""
from __future__ import annotations

from collections import defaultdict
import datetime as _dt
import time
from typing import Any
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from stream_store import ALL_EGRESS_POLICIES, StreamEvent, StreamEventWrite, StreamStore, canonical_json, sha256_hex

HEALTH_ROUTING_FLAGS = frozenset({"situational", "dream"})
_VITAL_SNAPSHOT_METRICS = frozenset({
    "heart_rate", "resting_heart_rate", "hrv_sdnn", "oxygen_saturation",
    "respiratory_rate", "wrist_temperature", "vo2_max",
    "environmental_audio_exposure", "headphone_audio_exposure", "steps",
})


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
    *,
    synced_at: float | None = None,
    payload_sha256: str = "",
) -> list[tuple[str, int, str]]:
    """Expand sleep sessions, workouts, and daily health summaries directly into StreamStore."""
    device_id = str(snapshot.get("device_id") or "")
    state = str(snapshot.get("state") or "")
    revision = int(snapshot.get("revision") or 1)
    zone_name = str(snapshot.get("timezone") or "UTC")
    tz = _resolve_tz(zone_name)
    win_start = float(snapshot.get("window_start") or 0.0)
    win_end = float(snapshot.get("window_end") or 0.0)
    origin_prefix = f"momoagent://health/{device_id}/"

    raw_obs = list(snapshot.get("observations") or []) if state == "enabled" else []
    latest_vitals: dict[str, dict[str, Any]] = {}
    for obs in sorted(raw_obs, key=lambda o: (float(o["end"]), float(o["start"]))):
        metric = str(obs.get("metric") or "")
        if metric in _VITAL_SNAPSHOT_METRICS:
            latest_vitals[metric] = {
                "value": obs["value"],
                "unit": obs["unit"],
                "start": float(obs["start"]),
                "end": float(obs["end"]),
                "source_name": str(obs.get("source_name") or ""),
            }
    eff_payload_sha = payload_sha256 or sha256_hex(canonical_json(snapshot))
    meta_entry: dict[str, Any] = {
        "device_id": device_id,
        "revision": revision,
        "state": state,
        "observed_at": float(snapshot.get("observed_at") or 0.0),
        "window_start": win_start,
        "window_end": win_end,
        "timezone": zone_name,
        "synced_at": float(time.time() if synced_at is None else synced_at),
        "latest_vitals": latest_vitals,
        "observations": raw_obs,
        "payload_sha256": eff_payload_sha,
    }

    if state != "enabled":
        meta_entry["event_ids"] = []
        with stream_store.write():
            stream_store.update_meta_dict("snapshot_meta:health", device_id, meta_entry)
            stream_store.soft_delete_by_origin_prefix(origin_prefix, modality="health")
        return []

    events: list[StreamEventWrite] = []
    for slp in snapshot.get("sleep_sessions") or []:
        sid = str(slp["id"])
        s_ts, e_ts = float(slp["start"]), max(float(slp["start"]), float(slp["end"]))
        asleep_s = float(slp.get("asleep_seconds") or 0.0)
        in_bed_s = float(slp.get("in_bed_seconds") or 0.0)
        deep_s = float(slp.get("deep_seconds") or 0.0)
        core_s = float(slp.get("core_seconds") or 0.0)
        rem_s = float(slp.get("rem_seconds") or 0.0)
        awake_s = float(slp.get("awake_seconds") or 0.0)
        asleep_h, deep_h, rem_h, core_h = (round(v / 3600.0, 2) for v in (asleep_s, deep_s, rem_s, core_s))
        bed_hm = _dt.datetime.fromtimestamp(s_ts, tz).strftime("%H:%M")
        wake_hm = _dt.datetime.fromtimestamp(e_ts, tz).strftime("%H:%M")
        events.append(StreamEventWrite(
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
                "asleep_seconds": asleep_s,
                "in_bed_seconds": in_bed_s,
                "deep_seconds": deep_s,
                "core_seconds": core_s,
                "rem_seconds": rem_s,
                "awake_seconds": awake_s,
                "asleep_hours": asleep_h,
                "in_bed_hours": round(in_bed_s / 3600.0, 2),
                "deep_hours": deep_h,
                "core_hours": core_h,
                "rem_hours": rem_h,
                "awake_hours": round(awake_s / 3600.0, 2),
                "source_name": str(slp.get("source_name") or ""),
                "source_bundle": str(slp.get("source_bundle") or ""),
                "timezone": zone_name,
            },
            origin_ref=f"{origin_prefix}sleep/{sid}",
            trust_level="observed_ambient",
            egress_policy="cloud_ok",
            routing_flags=HEALTH_ROUTING_FLAGS,
        ))

    for wk in snapshot.get("workouts") or []:
        wid = str(wk["id"])
        s_ts, e_ts = float(wk["start"]), max(float(wk["start"]), float(wk["end"]))
        act_type = str(wk.get("activity_type") or "workout")
        dur_s = float(wk.get("duration_seconds") if wk.get("duration_seconds") is not None else (e_ts - s_ts))
        dur_min = round(dur_s / 60.0, 1)
        kcal, dist = wk.get("active_energy_kcal"), wk.get("distance_meters")
        parts = [f"运动 {act_type} {dur_min} 分钟"]
        if kcal is not None:
            parts.append(f"{round(float(kcal))} kcal")
        if dist is not None and float(dist) > 0:
            parts.append(f"{round(float(dist) / 1000.0, 2)} km")
        events.append(StreamEventWrite(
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
                "duration_seconds": dur_s,
                "duration_minutes": dur_min,
                "active_energy_kcal": kcal,
                "distance_meters": dist,
                "source_name": str(wk.get("source_name") or ""),
                "source_bundle": str(wk.get("source_bundle") or ""),
                "timezone": zone_name,
            },
            origin_ref=f"{origin_prefix}workout/{wid}",
            trust_level="observed_ambient",
            egress_policy="cloud_ok",
            routing_flags=HEALTH_ROUTING_FLAGS,
        ))

    day_metrics: dict[str, dict[str, Any]] = defaultdict(dict)
    for ring in snapshot.get("activity_summaries") or []:
        day = str(ring.get("date") or "")
        if day:
            day_metrics[day]["activity_summary"] = ring
    for obs in raw_obs:
        metric = str(obs.get("metric") or "")
        if metric not in ("steps", "resting_heart_rate", "hrv_sdnn", "oxygen_saturation", "vo2_max", "wrist_temperature"):
            continue
        end_ts = float(obs["end"])
        day = _dt.datetime.fromtimestamp(end_ts, tz).strftime("%Y-%m-%d")
        prev = day_metrics[day].get(metric)
        if prev is None or end_ts >= float(prev["end"]):
            day_metrics[day][metric] = {
                "value": obs["value"], "unit": obs["unit"], "end": end_ts, "source_name": obs.get("source_name") or "",
            }

    for day, info in sorted(day_metrics.items()):
        try:
            day_date = _dt.date.fromisoformat(day)
        except ValueError:
            continue
        s_ts = _dt.datetime.combine(day_date, _dt.time(0, 0), tzinfo=tz).timestamp()
        e_ts = _dt.datetime.combine(day_date, _dt.time(23, 59, 59), tzinfo=tz).timestamp()
        desc = [f"{day} 健康日汇总"]
        if "steps" in info:
            desc.append(f"步数 {int(round(float(info['steps']['value'])))}")
        if "resting_heart_rate" in info:
            desc.append(f"静息心率 {info['resting_heart_rate']['value']} bpm")
        if "hrv_sdnn" in info:
            desc.append(f"HRV {info['hrv_sdnn']['value']} ms")
        if isinstance(info.get("activity_summary"), dict) and info["activity_summary"].get("active_energy_kcal") is not None:
            desc.append(f"活动消耗 {round(float(info['activity_summary']['active_energy_kcal']))} kcal")
        events.append(StreamEventWrite(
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
            facets={"subkind": "daily_summary", "date": day, **info, "timezone": zone_name},
            origin_ref=f"{origin_prefix}daily_summary/{day}",
            trust_level="observed_ambient",
            egress_policy="cloud_ok",
            routing_flags=HEALTH_ROUTING_FLAGS,
        ))

    meta_entry["event_ids"] = [ev.id for ev in events]
    current_ids = set(meta_entry["event_ids"])
    win_end_pad = win_end + 60.0
    with stream_store.write():
        stream_store.update_meta_dict("snapshot_meta:health", device_id, meta_entry)
        existing_rows = stream_store.db.execute(
            "SELECT id, start_at, end_at FROM stream_events "
            "WHERE modality='health' AND device_id=? AND deleted=0 AND excluded=0",
            (device_id,),
        ).fetchall()
        stale_ids = [
            str(r["id"]) for r in existing_rows
            if str(r["id"]) not in current_ids and (win_end <= 0 or (float(r["end_at"]) >= win_start and float(r["start_at"]) <= win_end_pad))
        ]
        return stream_store.replace_events(stale_ids, events) if stale_ids else stream_store.upsert_events(events)


def read_health_device_snapshot(
    stream_store: StreamStore, device_id: str, meta: dict[str, Any],
) -> dict[str, Any]:
    """Reconstruct one HealthKit v2 device snapshot directly from StreamStore."""
    rev = int(meta.get("revision") or 1)
    state = str(meta.get("state") or "disabled")
    sleep_sessions: list[dict[str, Any]] = []
    workouts: list[dict[str, Any]] = []
    activity_summaries: list[dict[str, Any]] = []

    if state == "enabled":
        events: list[StreamEvent] = []
        if isinstance(meta.get("event_ids"), list):
            events = stream_store.get_events_by_ids(meta["event_ids"], egress_allowed=ALL_EGRESS_POLICIES)
        else:
            cursor: str | None = None
            while True:
                win = stream_store.query_window(
                    0.0, 253_402_300_800.0, modalities=["health"],
                    egress_allowed=ALL_EGRESS_POLICIES, limit=500, cursor=cursor, order="asc",
                )
                for ev in win["events"]:
                    if ev.device_id != device_id:
                        continue
                    if ev.facets.get("snapshot_revision") is not None and int(ev.facets["snapshot_revision"]) != rev:
                        continue
                    events.append(ev)
                cursor = win["next_cursor"]
                if not cursor:
                    break

        for ev in events:
            f = ev.facets
            sub = f.get("subkind")
            if sub == "sleep":
                sleep_sessions.append({
                    "id": str(f.get("sleep_id") or ev.id),
                    "start": ev.start_at,
                    "end": ev.end_at,
                    "asleep_seconds": float(f.get("asleep_seconds") if f.get("asleep_seconds") is not None else float(f.get("asleep_hours") or 0.0) * 3600.0),
                    "in_bed_seconds": float(f.get("in_bed_seconds") if f.get("in_bed_seconds") is not None else float(f.get("in_bed_hours") or 0.0) * 3600.0),
                    "deep_seconds": float(f.get("deep_seconds") if f.get("deep_seconds") is not None else float(f.get("deep_hours") or 0.0) * 3600.0),
                    "core_seconds": float(f.get("core_seconds") if f.get("core_seconds") is not None else float(f.get("core_hours") or 0.0) * 3600.0),
                    "rem_seconds": float(f.get("rem_seconds") if f.get("rem_seconds") is not None else float(f.get("rem_hours") or 0.0) * 3600.0),
                    "awake_seconds": float(f.get("awake_seconds") if f.get("awake_seconds") is not None else float(f.get("awake_hours") or 0.0) * 3600.0),
                    "source_name": str(f.get("source_name") or ""),
                    "source_bundle": str(f.get("source_bundle") or ""),
                })
            elif sub == "workout":
                workouts.append({
                    "id": str(f.get("workout_id") or ev.id),
                    "activity_type": str(f.get("activity_type") or ""),
                    "start": ev.start_at,
                    "end": ev.end_at,
                    "duration_seconds": float(f.get("duration_seconds") if f.get("duration_seconds") is not None else float(f.get("duration_minutes") or 0.0) * 60.0),
                    "active_energy_kcal": f.get("active_energy_kcal"),
                    "distance_meters": f.get("distance_meters"),
                    "source_name": str(f.get("source_name") or ""),
                    "source_bundle": str(f.get("source_bundle") or ""),
                })
            elif sub == "daily_summary" and isinstance(f.get("activity_summary"), dict):
                activity_summaries.append(dict(f["activity_summary"]))

    return {
        "device_id": device_id,
        "revision": rev,
        "state": state,
        "observed_at": float(meta.get("observed_at") or 0.0),
        "window_start": float(meta.get("window_start") or 0.0),
        "window_end": float(meta.get("window_end") or 0.0),
        "timezone": str(meta.get("timezone") or "UTC"),
        "observations": [dict(o) for o in (meta.get("observations") or []) if isinstance(o, dict)] if state == "enabled" else [],
        "sleep_sessions": sleep_sessions,
        "workouts": workouts,
        "activity_summaries": activity_summaries,
    }

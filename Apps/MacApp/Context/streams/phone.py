"""Phone sources (visits, calendar, reminders, motion) modality ingestor for StreamStore."""
from __future__ import annotations

import datetime as _dt
import math
from typing import Any
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from stream_store import StreamEventWrite, StreamStore

KIND_TO_MODALITY = {
    "visits": "location",
    "calendar": "calendar",
    "reminders": "reminder",
    "motion": "motion",
}

MOTION_LABELS_ZH = {
    "stationary": "静止",
    "walking": "步行",
    "running": "跑步",
    "cycling": "骑行",
    "automotive": "乘车",
    "unknown": "移动状态未知",
}


def _tz_offset_seconds(zone_name: str, ts: float) -> int | None:
    try:
        tz = ZoneInfo(zone_name)
        off = _dt.datetime.fromtimestamp(ts, tz).utcoffset()
        return int(off.total_seconds()) if off is not None else None
    except (ZoneInfoNotFoundError, ValueError, OSError):
        return None


def _coalesce_motion_records(records: list[dict[str, Any]]) -> list[dict[str, Any]]:
    ordered = sorted(records, key=lambda r: (float(r.get("start") or 0.0), str(r.get("id") or "")))
    merged: list[dict[str, Any]] = []
    for rec in ordered:
        act = str(rec.get("title") or "unknown")
        s_ts = float(rec.get("start") or 0.0)
        e_ts = float(rec["end"]) if rec.get("end") is not None else s_ts
        complete = rec.get("end") is not None
        if merged and merged[-1]["activity"] == act and (s_ts - merged[-1]["end"]) <= 120.0:
            merged[-1]["end"] = max(merged[-1]["end"], e_ts)
            merged[-1]["complete"] = merged[-1]["complete"] and complete
            merged[-1]["ids"].append(str(rec.get("id") or ""))
        else:
            merged.append({
                "activity": act,
                "start": s_ts,
                "end": max(s_ts, e_ts),
                "complete": complete,
                "source_name": str(rec.get("source_name") or "iPhone"),
                "ids": [str(rec.get("id") or "")],
            })
    return merged


def publish_phone_snapshot(
    stream_store: StreamStore,
    snapshot: dict[str, Any],
) -> list[tuple[str, int, str]]:
    """Expand one validated phone source snapshot into StreamEvents (and tombstones when disabled/cancelled)."""
    kind = str(snapshot.get("kind") or "")
    modality = KIND_TO_MODALITY.get(kind)
    if modality is None:
        return []
    device_id = str(snapshot.get("device_id") or "")
    state = str(snapshot.get("state") or "")
    zone_name = str(snapshot.get("timezone") or "UTC")
    window_start = snapshot.get("window_start")
    window_end = snapshot.get("window_end")
    observed_at = snapshot.get("observed_at")
    records = snapshot.get("records") or []

    origin_prefix = f"momoagent://phone/{kind}/{device_id}/"
    # Persist lightweight per-device sync state envelope atomically in stream_meta so downstream
    # consumers never query legacy phone_source_snapshots directly.
    meta_entry: dict[str, Any] = {
        "device_id": device_id,
        "kind": kind,
        "revision": int(snapshot.get("revision") or 1),
        "state": state,
        "timezone": zone_name,
    }
    if observed_at is not None:
        meta_entry["observed_at"] = float(observed_at)
    if window_start is not None:
        meta_entry["window_start"] = float(window_start)
    if window_end is not None:
        meta_entry["window_end"] = float(window_end)
    stream_store.update_meta_dict(f"snapshot_meta:phone:{kind}", device_id, meta_entry)

    if state in ("disabled", "needs_permission"):
        stream_store.soft_delete_by_origin_prefix(origin_prefix, modality=modality)
        return []
    if state not in ("enabled", "foreground_only"):
        return []

    win_start_f = float(window_start) if window_start is not None else 0.0
    win_end_f = float(window_end) if window_end is not None else 0.0
    obs_f = float(observed_at) if observed_at is not None else win_end_f

    events: list[StreamEventWrite] = []
    if kind == "visits":
        for rec in records:
            has_start = "start" in rec and rec["start"] is not None
            has_end = "end" in rec and rec["end"] is not None
            if not has_start and not has_end:
                continue
            try:
                s_ts = float(rec["start"]) if has_start else float(rec["end"])
                e_ts = float(rec["end"]) if has_end else s_ts
                acc = float(rec.get("accuracy") or 0.0)
                lat = float(rec["latitude"])
                lng = float(rec["longitude"])
            except (KeyError, TypeError, ValueError):
                continue
            if not all(math.isfinite(v) for v in (s_ts, e_ts, acc, lat, lng)):
                continue
            if e_ts < s_ts:
                e_ts = s_ts
            rid = str(rec["id"])
            title = str(rec.get("title") or "").strip() or "到访地点"
            text = f"{title}（坐标 {lat:.4f},{lng:.4f}，精度 {round(acc)}m）"
            events.append(
                StreamEventWrite(
                    id=f"location:{device_id}:{rid}",
                    modality="location",
                    channel="ios_visits",
                    device_id=device_id,
                    start_at=s_ts,
                    end_at=e_ts,
                    timezone_offset=_tz_offset_seconds(zone_name, s_ts),
                    boundary_complete=bool(has_start and has_end),
                    title=title,
                    text=text,
                    tags=("visit", str(rec.get("source_name") or "iPhone")),
                    facets={
                        "record_id": rid,
                        "latitude": lat,
                        "longitude": lng,
                        "accuracy": acc,
                        "has_arrival": has_start,
                        "has_departure": has_end,
                        "source_name": str(rec.get("source_name") or ""),
                        "timezone": zone_name,
                        "snapshot_revision": int(snapshot.get("revision") or 1),
                    },
                    origin_ref=f"{origin_prefix}{rid}",
                    trust_level="observed_ambient",
                    egress_policy="cloud_ok",
                    routing_flags=frozenset({"situational", "dream", "pulse"}),
                )
            )
    elif kind == "calendar":
        for rec in records:
            s_ts = float(rec["start"])
            e_ts = max(s_ts, float(rec["end"]))
            rid = str(rec["id"])
            title = str(rec.get("title") or "").strip() or "(无标题日程)"
            cal_name = str(rec.get("source_name") or "")
            all_day = bool(rec.get("all_day"))
            text = f"[日程计划] {title}" + (f"（日历：{cal_name}）" if cal_name else "")
            events.append(
                StreamEventWrite(
                    id=f"calendar:{device_id}:{rid}",
                    modality="calendar",
                    channel="ios_calendar",
                    device_id=device_id,
                    start_at=s_ts,
                    end_at=e_ts,
                    timezone_offset=_tz_offset_seconds(zone_name, s_ts),
                    boundary_complete=True,
                    title=title,
                    text=text,
                    tags=("calendar", "all_day" if all_day else "timed"),
                    facets={
                        "record_id": rid,
                        "all_day": all_day,
                        "calendar_name": cal_name,
                        "is_plan": True,
                        "timezone": zone_name,
                        "snapshot_revision": int(snapshot.get("revision") or 1),
                    },
                    origin_ref=f"{origin_prefix}{rid}",
                    trust_level="self_authored",
                    egress_policy="cloud_ok",
                    routing_flags=frozenset({"search", "situational", "dream", "pulse"}),
                )
            )
    elif kind == "reminders":
        for rec in records:
            rid = str(rec["id"])
            due_ts = float(rec["start"]) if rec.get("start") is not None else obs_f
            title = str(rec.get("title") or "").strip() or "(无标题提醒)"
            list_name = str(rec.get("source_name") or "")
            has_due = rec.get("start") is not None
            text = f"[未完成提醒] {title}" + (f"（列表：{list_name}）" if list_name else "")
            events.append(
                StreamEventWrite(
                    id=f"reminder:{device_id}:{rid}",
                    modality="reminder",
                    channel="ios_reminders",
                    device_id=device_id,
                    start_at=due_ts,
                    end_at=due_ts,
                    timezone_offset=_tz_offset_seconds(zone_name, due_ts),
                    boundary_complete=has_due,
                    title=title,
                    text=text,
                    tags=("reminder", "dated" if has_due else "undated"),
                    facets={
                        "record_id": rid,
                        "list_name": list_name,
                        "has_due": has_due,
                        "due_at": due_ts if has_due else None,
                        "completed": False,
                        "timezone": zone_name,
                        "snapshot_revision": int(snapshot.get("revision") or 1),
                    },
                    origin_ref=f"{origin_prefix}{rid}",
                    trust_level="self_authored",
                    egress_policy="cloud_ok",
                    routing_flags=frozenset({"search", "situational", "dream", "pulse"}),
                )
            )
    elif kind == "motion":
        for seg in _coalesce_motion_records(records):
            s_ts = seg["start"]
            e_ts = seg["end"]
            act = seg["activity"]
            label = MOTION_LABELS_ZH.get(act, act)
            dur_min = round((e_ts - s_ts) / 60.0, 1)
            rid = f"{act}:{int(s_ts)}"
            events.append(
                StreamEventWrite(
                    id=f"motion:{device_id}:{rid}",
                    modality="motion",
                    channel="ios_motion",
                    device_id=device_id,
                    start_at=s_ts,
                    end_at=e_ts,
                    timezone_offset=_tz_offset_seconds(zone_name, s_ts),
                    boundary_complete=bool(seg["complete"]),
                    title=label,
                    text=f"{label}（约 {dur_min} 分钟）" if dur_min > 0 else label,
                    tags=("motion", act),
                    facets={
                        "activity": act,
                        "record_ids": seg["ids"],
                        "source_name": seg["source_name"],
                        "timezone": zone_name,
                    },
                    origin_ref=f"{origin_prefix}{rid}",
                    trust_level="observed_ambient",
                    egress_policy="cloud_ok",
                    routing_flags=frozenset({"situational", "dream", "pulse"}),
                )
            )

    # Reconcile disappeared records inside snapshot coverage window.
    stale_ids: list[str] = []
    if kind in ("visits", "calendar", "reminders"):
        current_ids = {ev.id for ev in events}
        existing_rows = stream_store.db.execute(
            "SELECT id, start_at, end_at FROM stream_events "
            "WHERE modality=? AND device_id=? AND deleted=0 AND excluded=0",
            (modality, device_id),
        ).fetchall()
        for r in existing_rows:
            eid = str(r["id"])
            if eid in current_ids:
                continue
            if kind == "reminders" or win_end_f <= 0 or (float(r["end_at"]) >= win_start_f and float(r["start_at"]) <= win_end_f):
                stale_ids.append(eid)

    if stale_ids:
        return stream_store.replace_events(stale_ids, events)
    return stream_store.upsert_events(events)

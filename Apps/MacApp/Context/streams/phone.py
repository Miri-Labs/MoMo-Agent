"""Phone sources (visits, calendar, reminders, motion) modality ingestor & reader for StreamStore."""
from __future__ import annotations

import datetime as _dt
import math
import time
from typing import Any
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from stream_store import ALL_EGRESS_POLICIES, StreamEvent, StreamEventWrite, StreamStore, canonical_json, sha256_hex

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
            merged[-1]["records"].append(dict(rec))
        else:
            merged.append({
                "activity": act,
                "start": s_ts,
                "end": max(s_ts, e_ts),
                "complete": complete,
                "source_name": str(rec.get("source_name") or "iPhone"),
                "ids": [str(rec.get("id") or "")],
                "records": [dict(rec)],
            })
    return merged


def publish_phone_snapshot(
    stream_store: StreamStore,
    snapshot: dict[str, Any],
    *,
    synced_at: float | None = None,
    payload_sha256: str = "",
    review_content_sha256: str | None = None,
) -> list[tuple[str, int, str]]:
    """Expand one validated phone source snapshot atomically into StreamStore (single source of truth)."""
    kind = str(snapshot.get("kind") or "")
    modality = KIND_TO_MODALITY.get(kind)
    if modality is None:
        return []
    device_id = str(snapshot.get("device_id") or "")
    state = str(snapshot.get("state") or "")
    zone_name = str(snapshot.get("timezone") or "UTC")
    revision = int(snapshot.get("revision") or 1)
    window_start = snapshot.get("window_start")
    window_end = snapshot.get("window_end")
    observed_at = snapshot.get("observed_at")
    records = snapshot.get("records") or []

    eff_payload_sha = payload_sha256 or sha256_hex(canonical_json(snapshot))
    if review_content_sha256 is None:
        eff_review_sha = (
            sha256_hex(canonical_json([zone_name, {str(r["id"]): r for r in records if isinstance(r, dict) and "id" in r}]))
            if records
            else ""
        )
    else:
        eff_review_sha = review_content_sha256

    origin_prefix = f"momoagent://phone/{kind}/{device_id}/"
    meta_entry: dict[str, Any] = {
        "device_id": device_id,
        "kind": kind,
        "revision": revision,
        "state": state,
        "timezone": zone_name,
        "synced_at": float(time.time() if synced_at is None else synced_at),
        "payload_sha256": eff_payload_sha,
    }
    if observed_at is not None:
        meta_entry["observed_at"] = float(observed_at)
    if window_start is not None:
        meta_entry["window_start"] = float(window_start)
    if window_end is not None:
        meta_entry["window_end"] = float(window_end)
    if eff_review_sha:
        meta_entry["review_content_sha256"] = eff_review_sha

    if state not in ("enabled", "foreground_only"):
        meta_entry["event_ids"] = []
        with stream_store.write():
            stream_store.update_meta_dict(f"snapshot_meta:phone:{kind}", device_id, meta_entry)
            stream_store.soft_delete_by_origin_prefix(origin_prefix, modality=modality)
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
            raw_title = rec.get("title")
            title = str(raw_title or "").strip() or "到访地点"
            events.append(StreamEventWrite(
                id=f"location:{device_id}:{rid}",
                modality="location",
                channel="ios_visits",
                device_id=device_id,
                start_at=s_ts,
                end_at=e_ts,
                timezone_offset=_tz_offset_seconds(zone_name, s_ts),
                boundary_complete=bool(has_start and has_end),
                title=title,
                text=f"{title}（坐标 {lat:.4f},{lng:.4f}，精度 {round(acc)}m）",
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
                    **({"raw_title": raw_title} if "title" in rec else {}),
                    **({"all_day": bool(rec["all_day"])} if "all_day" in rec else {}),
                },
                origin_ref=f"{origin_prefix}{rid}",
                trust_level="observed_ambient",
                egress_policy="cloud_ok",
                routing_flags=frozenset({"situational", "dream", "pulse"}),
            ))
    elif kind == "calendar":
        for rec in records:
            s_ts = float(rec["start"])
            e_ts = max(s_ts, float(rec["end"]))
            rid = str(rec["id"])
            raw_title = rec.get("title")
            title = str(raw_title or "").strip() or "(无标题日程)"
            cal_name = str(rec.get("source_name") or "")
            all_day = bool(rec.get("all_day"))
            events.append(StreamEventWrite(
                id=f"calendar:{device_id}:{rid}",
                modality="calendar",
                channel="ios_calendar",
                device_id=device_id,
                start_at=s_ts,
                end_at=e_ts,
                timezone_offset=_tz_offset_seconds(zone_name, s_ts),
                boundary_complete=True,
                title=title,
                text=f"[日程计划] {title}" + (f"（日历：{cal_name}）" if cal_name else ""),
                tags=("calendar", "all_day" if all_day else "timed"),
                facets={
                    "record_id": rid,
                    "all_day": all_day,
                    "calendar_name": cal_name,
                    "is_plan": True,
                    "timezone": zone_name,
                    **({"raw_title": raw_title} if "title" in rec else {}),
                },
                origin_ref=f"{origin_prefix}{rid}",
                trust_level="self_authored",
                egress_policy="cloud_ok",
                routing_flags=frozenset({"search", "situational", "dream", "pulse"}),
            ))
    elif kind == "reminders":
        for rec in records:
            rid = str(rec["id"])
            due_ts = float(rec["start"]) if rec.get("start") is not None else obs_f
            raw_title = rec.get("title")
            title = str(raw_title or "").strip() or "(无标题提醒)"
            list_name = str(rec.get("source_name") or "")
            has_due = rec.get("start") is not None
            raw_end = rec.get("end")
            end_ts = max(due_ts, float(raw_end)) if raw_end is not None else due_ts
            events.append(StreamEventWrite(
                id=f"reminder:{device_id}:{rid}",
                modality="reminder",
                channel="ios_reminders",
                device_id=device_id,
                start_at=due_ts,
                end_at=end_ts,
                timezone_offset=_tz_offset_seconds(zone_name, due_ts),
                boundary_complete=has_due,
                title=title,
                text=f"[未完成提醒] {title}" + (f"（列表：{list_name}）" if list_name else ""),
                tags=("reminder", "dated" if has_due else "undated"),
                facets={
                    "record_id": rid,
                    "list_name": list_name,
                    "has_due": has_due,
                    "due_at": due_ts if has_due else None,
                    "completed": False,
                    "timezone": zone_name,
                    **({"raw_title": raw_title} if "title" in rec else {}),
                    **({"raw_end": float(raw_end)} if raw_end is not None else {}),
                    **({"all_day": bool(rec["all_day"])} if "all_day" in rec else {}),
                },
                origin_ref=f"{origin_prefix}{rid}",
                trust_level="self_authored",
                egress_policy="cloud_ok",
                routing_flags=frozenset({"search", "situational", "dream", "pulse"}),
            ))
    elif kind == "motion":
        used_motion_rids: set[str] = set()
        for seg in _coalesce_motion_records(records):
            s_ts, e_ts, act = seg["start"], seg["end"], seg["activity"]
            label = MOTION_LABELS_ZH.get(act, act)
            dur_min = round((e_ts - s_ts) / 60.0, 1)
            rid = f"{act}:{int(s_ts)}"
            if rid in used_motion_rids:
                rid = f"{rid}:{seg['ids'][0]}"
            used_motion_rids.add(rid)
            events.append(StreamEventWrite(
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
                    "records": seg["records"],
                    "source_name": seg["source_name"],
                    "timezone": zone_name,
                },
                origin_ref=f"{origin_prefix}{rid}",
                trust_level="observed_ambient",
                egress_policy="cloud_ok",
                routing_flags=frozenset({"situational", "dream", "pulse"}),
            ))

    meta_entry["event_ids"] = [ev.id for ev in events]
    current_ids = set(meta_entry["event_ids"])
    win_end_pad = win_end_f + 300.0 if kind == "visits" else win_end_f
    with stream_store.write():
        stream_store.update_meta_dict(f"snapshot_meta:phone:{kind}", device_id, meta_entry)
        # Reconcile disappeared records inside snapshot coverage window.
        existing_rows = stream_store.db.execute(
            "SELECT id, start_at, end_at FROM stream_events "
            "WHERE modality=? AND device_id=? AND deleted=0 AND excluded=0",
            (modality, device_id),
        ).fetchall()
        stale_ids = [
            str(r["id"])
            for r in existing_rows
            if str(r["id"]) not in current_ids
            and (kind == "reminders" or win_end_f <= 0 or (float(r["end_at"]) >= win_start_f and float(r["start_at"]) <= win_end_pad))
        ]
        return stream_store.replace_events(stale_ids, events) if stale_ids else stream_store.upsert_events(events)


def _event_to_phone_records(kind: str, ev: StreamEvent) -> list[dict[str, Any]]:
    f = ev.facets
    if kind == "motion":
        raw_recs = f.get("records")
        if isinstance(raw_recs, list) and raw_recs:
            return [dict(r) for r in raw_recs if isinstance(r, dict)]
        rec: dict[str, Any] = {
            "id": str((f.get("record_ids") or [ev.id])[-1]),
            "title": str(f.get("activity") or "unknown"),
            "source_name": str(f.get("source_name") or "iPhone"),
            "start": ev.start_at,
        }
        if ev.boundary_complete:
            rec["end"] = ev.end_at
        return [rec]

    rec = {"id": str(f.get("record_id") or ev.id)}
    if "raw_title" in f:
        rec["title"] = f["raw_title"]
    elif kind == "visits":
        if ev.title and ev.title != "到访地点":
            rec["title"] = ev.title
    elif ev.title and ev.title not in ("(无标题日程)", "(无标题提醒)"):
        rec["title"] = ev.title

    if kind == "visits":
        rec["source_name"] = str(f.get("source_name") or "")
        rec["latitude"] = f.get("latitude")
        rec["longitude"] = f.get("longitude")
        rec["accuracy"] = f.get("accuracy")
        if f.get("has_arrival", True):
            rec["start"] = ev.start_at
        if f.get("has_departure", ev.boundary_complete):
            rec["end"] = ev.end_at
        if "all_day" in f:
            rec["all_day"] = bool(f["all_day"])
    elif kind == "calendar":
        rec["source_name"] = str(f.get("calendar_name") or "")
        rec["start"] = ev.start_at
        rec["end"] = ev.end_at
        rec["all_day"] = bool(f.get("all_day"))
    elif kind == "reminders":
        rec["source_name"] = str(f.get("list_name") or "")
        if f.get("has_due") and f.get("due_at") is not None:
            rec["start"] = f["due_at"]
        if f.get("raw_end") is not None:
            rec["end"] = f["raw_end"]
        if "all_day" in f:
            rec["all_day"] = bool(f["all_day"])
    return [rec]


def read_phone_stream_records(
    stream_store: StreamStore,
    kind: str,
    device_id: str,
    *,
    snapshot_revision: int | None = None,
    meta: dict[str, Any] | None = None,
) -> list[dict[str, Any]]:
    """Reconstruct normalized wire records for one device snapshot directly from StreamStore."""
    modality = KIND_TO_MODALITY.get(kind)
    if modality is None:
        return []
    dev_meta = meta if meta is not None else stream_store.load_meta_dict(f"snapshot_meta:phone:{kind}").get(device_id)
    if isinstance(dev_meta, dict) and isinstance(dev_meta.get("event_ids"), list):
        events = stream_store.get_events_by_ids(dev_meta["event_ids"], egress_allowed=ALL_EGRESS_POLICIES)
        records: list[dict[str, Any]] = []
        for ev in events:
            records.extend(_event_to_phone_records(kind, ev))
        return records

    records = []
    cursor: str | None = None
    while True:
        page = stream_store.query_window(
            0.0, 253_402_300_800.0, modalities=[modality],
            egress_allowed=ALL_EGRESS_POLICIES, limit=500, cursor=cursor, order="asc",
        )
        for ev in page["events"]:
            if ev.device_id != device_id:
                continue
            if snapshot_revision is not None and ev.facets.get("snapshot_revision") is not None:
                if int(ev.facets["snapshot_revision"]) != snapshot_revision:
                    continue
            records.extend(_event_to_phone_records(kind, ev))
        cursor = page["next_cursor"]
        if not cursor:
            break
    return records

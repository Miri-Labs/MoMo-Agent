"""Synthesize a unified, factual Jarvis situational context snapshot backed by StreamStore + ephemeral device state."""
from __future__ import annotations

from contextlib import closing
import datetime as _dt
import json
from pathlib import Path
import sqlite3
import time
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from audio_pipeline import aggregate_acoustic_tags, format_acoustic_cue, query_acoustic_chunks
from device_telemetry import probe_mac_telemetry
from stream_store import CLOUD_EGRESS_ALLOWED, StreamStore

WEEKDAYS_ZH = ("周一", "周二", "周三", "周四", "周五", "周六", "周日")

MOTION_LABELS_ZH = {
    "walking": "步行中",
    "running": "跑步中",
    "cycling": "骑行中",
    "automotive": "乘车中",
}

WATCH_ACTIVITY_LABELS_ZH = {
    "recording": "录音中",
    "syncing": "同步中",
    "workout": "运动中",
}

BUILTIN_AUDIO_PORTS = frozenset({
    "Receiver",
    "Speaker",
    "AVAudioSessionPortBuiltInReceiver",
    "AVAudioSessionPortBuiltInSpeaker",
    "Built-In Receiver",
    "Built-In Speaker",
})

VITAL_KEYS = (
    "heart_rate",
    "resting_heart_rate",
    "hrv_sdnn",
    "oxygen_saturation",
    "respiratory_rate",
    "wrist_temperature",
    "vo2_max",
    "environmental_audio_exposure",
    "headphone_audio_exposure",
)


def _resolve_timezone(candidates: list[str], now_ts: float) -> tuple[_dt.tzinfo, str]:
    for zone_name in candidates:
        if isinstance(zone_name, str) and zone_name.strip():
            try:
                return ZoneInfo(zone_name.strip()), zone_name.strip()
            except ZoneInfoNotFoundError:
                continue
    local_dt = _dt.datetime.fromtimestamp(now_ts).astimezone()
    return local_dt.tzinfo or _dt.timezone.utc, str(local_dt.tzname() or "local")


def _fmt_hm(ts: float, tz: _dt.tzinfo) -> str:
    return _dt.datetime.fromtimestamp(float(ts), tz).strftime("%H:%M")


def _fmt_iso(ts: float, tz: _dt.tzinfo) -> str:
    return _dt.datetime.fromtimestamp(float(ts), tz).isoformat(timespec="minutes")


def _age_tag(age_seconds: float) -> str | None:
    if age_seconds > 900:
        return f"{int(age_seconds // 60)}m前"
    return None


def _load_latest_telemetry(store) -> list[dict]:
    rows = store.db.execute("SELECT payload, synced_at FROM device_telemetry_snapshots").fetchall()
    docs = []
    for row in rows:
        try:
            doc = json.loads(row["payload"])
            doc["_synced_at"] = row["synced_at"]
            docs.append(doc)
        except Exception:
            continue
    docs.sort(key=lambda d: float(d.get("observed_at") or 0.0), reverse=True)
    return docs


def _load_snapshot_meta(ss: StreamStore, key: str) -> list[dict]:
    docs = list(ss.load_meta_dict(key).values())
    docs.sort(key=lambda d: float(d.get("observed_at") or 0.0), reverse=True)
    return docs


def _build_concise_summary(
    *,
    devices: dict,
    mobility: dict,
    body: dict,
    schedule: dict,
    ambient_acoustics: dict | None = None,
    recent_screen: dict | None = None,
    now_ts: float,
) -> str:
    parts: list[str] = []

    watch = devices.get("watch")
    if isinstance(watch, dict) and not watch.get("stale"):
        w_tags: list[str] = []
        act = str(watch.get("activity") or "").strip()
        if act in WATCH_ACTIVITY_LABELS_ZH:
            w_tags.append(WATCH_ACTIVITY_LABELS_ZH[act])
        elif act and act.lower() not in ("idle", "standby", "none", "unknown"):
            w_tags.append(act[:12])
        if watch.get("battery_state") == "charging":
            w_tags.append("充电中")
        if (watch.get("pending_chunk_count") or 0) > 0 and "录音中" not in w_tags:
            w_tags.append(f"待传{watch['pending_chunk_count']}段")
        w_age = _age_tag(float(watch.get("age_seconds") or 0.0))
        if w_age:
            w_tags.append(w_age)
        batt = watch.get("battery_level")
        head = f"手表 {round(batt * 100)}%" if batt is not None else "手表"
        parts.append(f"{head}({', '.join(w_tags)})" if w_tags else head)

    phone = devices.get("phone")
    motion = mobility.get("motion")
    if isinstance(phone, dict) and not phone.get("stale"):
        p_tags: list[str] = []
        audio = phone.get("audio_route")
        if isinstance(audio, dict):
            port_type = str(audio.get("port_type") or "")
            port_name = str(audio.get("port_name") or "").strip()
            if port_name and port_type not in BUILTIN_AUDIO_PORTS and port_name not in BUILTIN_AUDIO_PORTS:
                p_tags.append(port_name[:20])
        if isinstance(motion, dict):
            m_label = MOTION_LABELS_ZH.get(str(motion.get("activity") or ""))
            if m_label:
                p_tags.append(m_label)
        if phone.get("battery_state") == "charging":
            p_tags.append("充电中")
        elif phone.get("low_power_mode"):
            p_tags.append("低电量模式")
        p_age = _age_tag(float(phone.get("age_seconds") or 0.0))
        if p_age:
            p_tags.append(p_age)
        batt = phone.get("battery_level")
        head = f"手机 {round(batt * 100)}%" if batt is not None else "手机"
        parts.append(f"{head}({', '.join(p_tags)})" if p_tags else head)
    elif isinstance(motion, dict):
        m_label = MOTION_LABELS_ZH.get(str(motion.get("activity") or ""))
        if m_label:
            m_age = _age_tag(float(motion.get("age_seconds") or 0.0))
            parts.append(f"{m_label}({m_age})" if m_age else m_label)

    mac = devices.get("mac") or {}
    mac_batt = mac.get("battery_level")
    mac_active = mac.get("user_active_at_mac")
    if mac_batt is not None or mac_active is not None:
        m_tags: list[str] = []
        if mac.get("power_source") == "ac" and mac_batt is not None:
            m_tags.append("外接电源")
        elif mac.get("battery_state") == "charging":
            m_tags.append("充电中")
        if mac_active is True:
            m_tags.append("桌面活跃")
        elif mac_active is False and (mac.get("hid_idle_seconds") or 0) >= 900:
            m_tags.append(f"桌面空闲{int(mac['hid_idle_seconds'] // 60)}m")
        if mac_batt is not None:
            head = f"Mac {round(mac_batt * 100)}%"
            parts.append(f"{head}({', '.join(m_tags)})" if m_tags else head)
        elif m_tags:
            parts.append(f"Mac({', '.join(m_tags)})")

    if isinstance(recent_screen, dict) and not recent_screen.get("stale") and recent_screen.get("active_app"):
        app_lbl = str(recent_screen["active_app"])[:16]
        win_lbl = str(recent_screen.get("window_title") or recent_screen.get("domain") or "")[:20]
        parts.append(f"屏幕 {app_lbl}({win_lbl})" if win_lbl else f"屏幕 {app_lbl}")

    sleep = body.get("latest_sleep")
    if isinstance(sleep, dict) and float(sleep.get("age_seconds") or 0.0) <= 20 * 3600 and (sleep.get("asleep_hours") or 0) > 0:
        parts.append(
            f"睡眠 {sleep['bedtime_local']}–{sleep['wake_time_local']}({sleep['asleep_hours']:.1f}h)"
        )

    today_act = body.get("today_activity") or {}
    steps = today_act.get("steps")
    if steps is not None and float(today_act.get("steps_age_seconds") or 0.0) <= 12 * 3600:
        steps_age = _age_tag(float(today_act.get("steps_age_seconds") or 0.0))
        step_str = f"今日 {int(round(steps))} 步"
        if steps_age and len(parts) < 3:
            step_str += f"({steps_age})"
        parts.append(step_str)

    visit = mobility.get("visit")
    if isinstance(visit, dict) and visit.get("title") and not visit.get("stale"):
        v_title = str(visit["title"]).strip()[:20]
        if v_title:
            parts.append(f"位置 {v_title}")

    upcoming = schedule.get("upcoming_events") or []
    if upcoming:
        ev0 = upcoming[0]
        mins = float(ev0.get("starts_in_minutes") or 0.0)
        if mins <= 120:
            title_short = str(ev0.get("title") or "日程")[:14]
            parts.append(f"日程 {ev0['start_local']} {title_short}")

    if isinstance(ambient_acoustics, dict) and not ambient_acoustics.get("stale"):
        cue = format_acoustic_cue(ambient_acoustics, max_hints=2)
        if cue:
            parts.append(f"声境 {cue[:28]}")

    out: list[str] = []
    for seg in parts:
        candidate = " · ".join([*out, seg])
        if len(candidate) >= 240:
            break
        out.append(seg)
    return " · ".join(out)[:239]


def _load_open_today_todos(
    data_dir,
    now_ts: float,
    limit: int = 16,
    tz: _dt.tzinfo | None = None,
) -> list[dict]:
    """Read open MoMo Today todos (including pending rollovers) read-only without creating or mutating SQLite."""
    if not data_dir:
        return []
    base = Path(data_dir)
    db_path = base / "runtime" / "interest_reading.sqlite"
    if not db_path.is_file():
        return []
    try:
        from interest_reading import (
            InterestReadingStore,
            _EPHEMERAL_DUE_RE,
            logical_today_day,
        )

        active_day = logical_today_day(base, now=now_ts, tz=tz)
        with closing(sqlite3.connect(f"{db_path.as_uri()}?mode=ro", uri=True, timeout=2.0)) as conn:
            conn.row_factory = sqlite3.Row
            tables = {
                str(r[0])
                for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()
            }
            if "today_todos" not in tables:
                return []
            cols = {str(r[1]) for r in conn.execute("PRAGMA table_info(today_todos)").fetchall()}
            has_status = "status" in cols
            has_origin_day = "origin_day" in cols
            has_reset_day = "carried_reset_day" in cols
            has_hint = "completion_hint" in cols
            status_expr = "status" if has_status else "CASE WHEN origin='manual' OR completed=1 THEN 'confirmed' ELSE 'suggested' END AS status"
            origin_day_expr = "origin_day" if has_origin_day else "day AS origin_day"
            reset_day_expr = "carried_reset_day" if has_reset_day else "'' AS carried_reset_day"
            hint_expr = "completion_hint" if has_hint else "'' AS completion_hint"
            committed_cond = "(origin = 'manual' OR status = 'confirmed')" if has_status else "origin = 'manual'"
            rows = conn.execute(
                f"""SELECT id, day, category, title, detail, due, source, {status_expr}, completed,
                           origin, {origin_day_expr}, {reset_day_expr}, {hint_expr}, sort_order, created_at
                    FROM today_todos
                    WHERE dismissed = 0
                      AND completed = 0
                      AND day <= ?
                    ORDER BY CASE WHEN day = ? THEN 0 ELSE 1 END,
                             CASE WHEN {committed_cond} THEN 0 ELSE 1 END,
                             day DESC,
                             CASE category WHEN 'work' THEN 0 ELSE 1 END,
                             sort_order ASC,
                             created_at ASC""",
                (active_day, active_day),
            ).fetchall()

            has_auto_rollover = any(
                str(r["day"]) < active_day
                and str(r["origin"] or "auto") != "manual"
                and str(r["status"] or "suggested") != "confirmed"
                for r in rows
            )
            seen_keys: set[str] = set()
            latest_closed_day: dict[str, str] = {}
            if has_auto_rollover:
                for existing in conn.execute("SELECT title FROM today_todos WHERE day = ?", (active_day,)).fetchall():
                    k = InterestReadingStore._normalize_todo_key(str(existing["title"] or ""))
                    if k:
                        seen_keys.add(k)
                for closed in conn.execute(
                    "SELECT day, title FROM today_todos WHERE day <= ? AND (completed = 1 OR dismissed = 1)",
                    (active_day,),
                ).fetchall():
                    k = InterestReadingStore._normalize_todo_key(str(closed["title"] or ""))
                    cday = str(closed["day"] or "")
                    if k and cday > latest_closed_day.get(k, ""):
                        latest_closed_day[k] = cday
        staged: list[tuple[tuple[int, int, int, float], dict]] = []
        for r in rows:
            row_day = str(r["day"])
            origin = str(r["origin"] or "auto")
            status = str(r["status"] or "confirmed")
            key = InterestReadingStore._normalize_todo_key(str(r["title"] or ""))
            is_committed = origin == "manual" or status == "confirmed"
            if row_day < active_day and not is_committed:
                if key and (key in seen_keys or latest_closed_day.get(key, "") >= row_day):
                    continue
            if key:
                seen_keys.add(key)
            origin_day = str(r["origin_day"] or "").strip() or row_day
            reset_day = str(r["carried_reset_day"] or "").strip()
            effective_day = active_day if row_day < active_day else row_day
            base_day = reset_day or origin_day or effective_day
            base_parsed = InterestReadingStore._parse_iso_day(base_day)
            base_ordinal = base_parsed.toordinal() if base_parsed is not None else 0
            raw_due = str(r["due"] or "").strip()
            effective_due = "" if (row_day < active_day and raw_due and _EPHEMERAL_DUE_RE.match(raw_due)) else raw_due
            carried_days = InterestReadingStore._compute_carried_days(effective_day, origin_day, reset_day)
            cat = str(r["category"])
            sort_key = (0 if cat == "work" else 1, -base_ordinal, int(r["sort_order"] or 0), float(r["created_at"] or 0.0))
            staged.append((
                sort_key,
                {
                    "id": str(r["id"]),
                    "day": effective_day,
                    "category": cat,
                    "title": str(r["title"]),
                    "detail": str(r["detail"] or ""),
                    "due": effective_due,
                    "source": str(r["source"] or ""),
                    "status": status,
                    "origin": origin,
                    "origin_day": origin_day,
                    "carried_days": carried_days,
                    "is_aging_backlog": False,
                    "completion_hint": str(r["completion_hint"] or "") if row_day == active_day else "",
                },
            ))
        staged.sort(key=lambda pair: pair[0])
        return [item for _, item in staged[: max(1, int(limit))]]
    except Exception:
        return []


def _read_recent_screen(ss: StreamStore, now_ts: float, tz: _dt.tzinfo) -> dict | None:
    """Summarize up to 10 minutes of permitted Mac screen activity (<= 400 chars)."""
    win = ss.query_window(
        now_ts - 600.0,
        now_ts + 5.0,
        modalities=["screen"],
        egress_allowed=CLOUD_EGRESS_ALLOWED,
        limit=6,
        order="desc",
    )
    events = win["events"]
    if not events:
        return None
    latest = events[0]
    age_s = round(max(0.0, now_ts - latest.end_at), 1)
    facets = latest.facets
    items = []
    summary_parts = []
    for ev in events:
        f = ev.facets
        app_name = str(f.get("app_name") or f.get("app_bundle") or "Mac")
        win_title = str(f.get("window_title") or f.get("domain") or "").strip()
        items.append({
            "id": ev.id,
            "app_name": app_name,
            "app_bundle": str(f.get("app_bundle") or ""),
            "window_title": win_title[:100],
            "domain": str(f.get("domain") or ""),
            "start_local": _fmt_hm(ev.start_at, tz),
            "end_local": _fmt_hm(ev.end_at, tz),
            "has_keyframes": bool(f.get("keyframe_refs")),
        })
        entry = f"{_fmt_hm(ev.start_at, tz)}-{_fmt_hm(ev.end_at, tz)} {app_name}"
        if win_title:
            entry += f" ({win_title[:36]})"
        summary_parts.append(entry)
    summary = "；".join(summary_parts)[:400]
    return {
        "state": "enabled",
        "active_app": str(facets.get("app_name") or facets.get("app_bundle") or ""),
        "app_bundle": str(facets.get("app_bundle") or ""),
        "window_title": str(facets.get("window_title") or "")[:120],
        "domain": str(facets.get("domain") or ""),
        "latest_event_id": latest.id,
        "latest_at": latest.end_at,
        "latest_local": _fmt_hm(latest.end_at, tz),
        "age_seconds": age_s,
        "stale": age_s > 600.0,
        "summary": summary,
        "items": items,
    }


def read_situational_context(store, data_dir=None, now: float | None = None) -> dict:
    now_ts = time.time() if now is None else float(now)
    ss = store.stream_store()

    telemetry_docs = _load_latest_telemetry(store)
    health_meta = _load_snapshot_meta(ss, "snapshot_meta:health")
    motion_meta = _load_snapshot_meta(ss, "snapshot_meta:phone:motion")
    visit_meta = _load_snapshot_meta(ss, "snapshot_meta:phone:visits")
    calendar_meta = _load_snapshot_meta(ss, "snapshot_meta:phone:calendar")
    reminder_meta = _load_snapshot_meta(ss, "snapshot_meta:phone:reminders")

    tz_candidates = [
        doc.get("timezone")
        for group in (telemetry_docs, motion_meta, calendar_meta, health_meta, visit_meta, reminder_meta)
        for doc in group
        if doc.get("state") in ("enabled", "foreground_only")
    ]
    tz, tz_name = _resolve_timezone(tz_candidates, now_ts)
    now_dt = _dt.datetime.fromtimestamp(now_ts, tz)
    today_str = now_dt.strftime("%Y-%m-%d")
    yesterday_str = (now_dt.date() - _dt.timedelta(days=1)).isoformat()

    clock = {
        "timestamp": now_ts,
        "iso_local": now_dt.isoformat(timespec="seconds"),
        "date": today_str,
        "time": now_dt.strftime("%H:%M"),
        "weekday": now_dt.strftime("%A"),
        "weekday_zh": WEEKDAYS_ZH[now_dt.weekday()],
        "timezone": tz_name,
    }

    # 2. Ephemeral Devices (Mac + iPhone + Watch)
    mac_info = probe_mac_telemetry(now=now_ts)
    enabled_telemetry = next((d for d in telemetry_docs if d.get("state") == "enabled"), None)
    telemetry_state = (
        "enabled"
        if enabled_telemetry is not None
        else (telemetry_docs[0]["state"] if telemetry_docs else "not_synced")
    )
    phone_info = None
    watch_info = None
    if enabled_telemetry is not None:
        obs_age = round(max(0.0, now_ts - float(enabled_telemetry["observed_at"])), 1)
        if isinstance(enabled_telemetry.get("phone"), dict):
            phone_info = {
                "device_id": enabled_telemetry["device_id"],
                "revision": enabled_telemetry["revision"],
                "observed_at": enabled_telemetry["observed_at"],
                "age_seconds": obs_age,
                "stale": obs_age > 1800,
                **enabled_telemetry["phone"],
            }
        if isinstance(enabled_telemetry.get("watch"), dict):
            w_raw = enabled_telemetry["watch"]
            w_age = round(max(0.0, now_ts - float(w_raw["sampled_at"])), 1)
            watch_info = {
                **w_raw,
                "age_seconds": w_age,
                "stale": w_age > 1800,
            }
    devices = {
        "telemetry_state": telemetry_state,
        "mac": mac_info,
        "phone": phone_info,
        "watch": watch_info,
    }

    # 3. Mobility & Place (from StreamStore)
    enabled_motion = next((d for d in motion_meta if d.get("state") == "enabled"), None)
    motion_state = (
        "enabled"
        if enabled_motion is not None
        else (motion_meta[0]["state"] if motion_meta else "not_synced")
    )
    motion_info = None
    if enabled_motion is not None:
        m_win = ss.query_window(
            now_ts - 48 * 3600,
            now_ts + 60,
            modalities=["motion"],
            egress_allowed=CLOUD_EGRESS_ALLOWED,
            limit=20,
            order="desc",
        )
        m_events = [e for e in m_win["events"] if e.device_id == enabled_motion["device_id"]]
        if m_events:
            m_events.sort(key=lambda e: (e.end_at, e.start_at))
            latest_m = m_events[-1]
            snap_age = max(0.0, now_ts - float(enabled_motion["observed_at"]))
            rec_age = max(0.0, now_ts - latest_m.end_at) if latest_m.boundary_complete else snap_age
            if snap_age < 1800 and rec_age < 1800:
                mf = latest_m.facets
                r_ids = mf.get("record_ids") or [latest_m.id]
                motion_info = {
                    "id": str(r_ids[-1]),
                    "activity": str(mf.get("activity") or "unknown"),
                    "start": latest_m.start_at,
                    "end": latest_m.end_at if latest_m.boundary_complete else None,
                    "source_name": str(mf.get("source_name") or "iPhone"),
                    "age_seconds": round(rec_age, 1),
                    "snapshot_age_seconds": round(snap_age, 1),
                }
            else:
                motion_state = "stale"

    enabled_visits = next((d for d in visit_meta if d.get("state") in ("enabled", "foreground_only")), None)
    visit_info = None
    if enabled_visits is not None:
        v_win = ss.query_window(
            now_ts - 9 * 86400,
            now_ts + 300,
            modalities=["location"],
            egress_allowed=CLOUD_EGRESS_ALLOWED,
            limit=100,
            order="desc",
        )
        v_events = [e for e in v_win["events"] if e.device_id == enabled_visits["device_id"]]
        if v_events:
            def _v_sort_key(ev):
                f = ev.facets
                ongoing = bool(f.get("has_arrival", True) and not f.get("has_departure", ev.boundary_complete))
                return (float("inf") if ongoing else ev.end_at, ev.start_at)
            v_events.sort(key=_v_sort_key)
            latest_v = v_events[-1]
            vf = latest_v.facets
            has_arr = bool(vf.get("has_arrival", True))
            has_dep = bool(vf.get("has_departure", latest_v.boundary_complete))
            ongoing = has_arr and not has_dep
            v_title = latest_v.title if latest_v.title and latest_v.title != "到访地点" else None
            visit_ref_ts = latest_v.end_at if has_dep else latest_v.start_at
            visit_age = round(max(0.0, now_ts - visit_ref_ts), 1)
            visit_snap_age = round(max(0.0, now_ts - float(enabled_visits["observed_at"])), 1)
            visit_stale = bool(not ongoing and (visit_age > 12 * 3600 or visit_snap_age > 24 * 3600))
            visit_info = {
                "id": str(vf.get("record_id") or latest_v.id),
                **({"title": v_title} if v_title else {}),
                "latitude": vf.get("latitude"),
                "longitude": vf.get("longitude"),
                "accuracy": vf.get("accuracy"),
                "start": latest_v.start_at if has_arr else None,
                "end": latest_v.end_at if has_dep else None,
                "start_local": _fmt_iso(latest_v.start_at, tz) if has_arr else None,
                "end_local": _fmt_iso(latest_v.end_at, tz) if has_dep else None,
                "ongoing": ongoing,
                "source_name": str(vf.get("source_name") or ""),
                "age_seconds": visit_age,
                "snapshot_age_seconds": visit_snap_age,
                "stale": visit_stale,
            }
    mobility_and_place = {
        "motion_state": motion_state,
        "motion": motion_info,
        "visit_state": enabled_visits["state"] if enabled_visits else (visit_meta[0]["state"] if visit_meta else "not_synced"),
        "visit": visit_info,
    }

    # 4. Body & Sleep (from StreamStore)
    enabled_health = next((d for d in health_meta if d.get("state") == "enabled"), None)
    health_state = (
        "enabled"
        if enabled_health is not None
        else (health_meta[0]["state"] if health_meta else "not_synced")
    )
    latest_sleep = None
    today_activity = {"date": today_str, "steps": None, "steps_age_seconds": None, "activity_summary": None}
    recent_workouts: list[dict] = []
    vitals: dict[str, dict] = {}

    if enabled_health is not None:
        h_dev = enabled_health["device_id"]
        h_win = ss.query_window(
            now_ts - 10 * 86400,
            now_ts + 86400,
            modalities=["health"],
            egress_allowed=CLOUD_EGRESS_ALLOWED,
            limit=200,
            order="desc",
        )
        h_events = [e for e in h_win["events"] if e.device_id == h_dev]
        sleep_events = [e for e in h_events if e.facets.get("subkind") == "sleep"]
        if sleep_events:
            sleep_events.sort(key=lambda e: e.end_at, reverse=True)
            s0 = sleep_events[0]
            sf = s0.facets
            s_age = round(max(0.0, now_ts - s0.end_at), 1)
            latest_sleep = {
                "id": str(sf.get("sleep_id") or s0.id),
                "start": s0.start_at,
                "end": s0.end_at,
                "bedtime_local": _fmt_hm(s0.start_at, tz),
                "wake_time_local": _fmt_hm(s0.end_at, tz),
                "start_iso": _fmt_iso(s0.start_at, tz),
                "end_iso": _fmt_iso(s0.end_at, tz),
                "asleep_hours": float(sf.get("asleep_hours") or 0.0),
                "in_bed_hours": float(sf.get("in_bed_hours") or 0.0),
                "stages_hours": {
                    "deep": float(sf.get("deep_hours") or 0.0),
                    "core": float(sf.get("core_hours") or 0.0),
                    "rem": float(sf.get("rem_hours") or 0.0),
                    "awake": float(sf.get("awake_hours") or 0.0),
                },
                "age_seconds": s_age,
                "age_hours": round(s_age / 3600.0, 1),
                "stale": s_age > 24 * 3600,
                "source_name": str(sf.get("source_name") or ""),
            }

        daily_events = [e for e in h_events if e.facets.get("subkind") == "daily_summary"]
        daily_events.sort(key=lambda e: str(e.facets.get("date") or ""), reverse=True)
        ring_ev = next((e for e in daily_events if e.facets.get("date") == today_str and e.facets.get("activity_summary")), None)
        if ring_ev is None:
            ring_ev = next((e for e in daily_events if e.facets.get("activity_summary")), None)
        if ring_ev is not None:
            today_activity["activity_summary"] = ring_ev.facets.get("activity_summary")

        latest_vitals_map = enabled_health.get("latest_vitals") or {}
        st_obs = latest_vitals_map.get("steps")
        if isinstance(st_obs, dict):
            st_end = float(st_obs["end"])
            st_day = _dt.datetime.fromtimestamp(st_end, tz).strftime("%Y-%m-%d")
            if st_day == today_str or (now_ts - st_end) <= 18 * 3600:
                today_activity["steps"] = st_obs["value"]
                today_activity["steps_age_seconds"] = round(max(0.0, now_ts - st_end), 1)
        for metric in VITAL_KEYS:
            obs = latest_vitals_map.get(metric)
            if not isinstance(obs, dict):
                continue
            age_s = round(max(0.0, now_ts - float(obs["end"])), 1)
            stale_cutoff = 86400 if metric in ("resting_heart_rate", "vo2_max", "wrist_temperature") else 7200
            vitals[metric] = {
                "value": obs["value"],
                "unit": obs["unit"],
                "end": obs["end"],
                "end_local": _fmt_hm(obs["end"], tz),
                "age_seconds": age_s,
                "stale": age_s > stale_cutoff,
                "source_name": obs.get("source_name") or "",
            }

        wk_events = [e for e in h_events if e.facets.get("subkind") == "workout"]
        wk_events.sort(key=lambda e: e.end_at, reverse=True)
        for wk in wk_events:
            wk_day = _dt.datetime.fromtimestamp(wk.end_at, tz).strftime("%Y-%m-%d")
            if wk_day in (today_str, yesterday_str) or (now_ts - wk.end_at) <= 48 * 3600:
                wf = wk.facets
                recent_workouts.append({
                    "id": str(wf.get("workout_id") or wk.id),
                    "activity_type": str(wf.get("activity_type") or ""),
                    "start": wk.start_at,
                    "end": wk.end_at,
                    "start_local": _fmt_iso(wk.start_at, tz),
                    "end_local": _fmt_iso(wk.end_at, tz),
                    "duration_minutes": float(wf.get("duration_minutes") or 0.0),
                    "active_energy_kcal": wf.get("active_energy_kcal"),
                    "distance_meters": wf.get("distance_meters"),
                    "age_seconds": round(max(0.0, now_ts - wk.end_at), 1),
                    "source_name": str(wf.get("source_name") or ""),
                })

    body_and_sleep = {
        "health_state": health_state,
        "latest_sleep": latest_sleep,
        "today_activity": today_activity,
        "recent_workouts": recent_workouts[:10],
        "vitals": vitals,
    }

    # 5. Schedule (Calendar + Reminders from StreamStore + Today Todos)
    enabled_cal = next((d for d in calendar_meta if d.get("state") == "enabled"), None)
    upcoming_events: list[dict] = []
    extended_events: list[dict] = []
    if enabled_cal is not None:
        horizon_12h = now_ts + 12 * 3600
        horizon_36h = now_ts + 36 * 3600
        cal_win = ss.query_window(
            now_ts,
            horizon_36h,
            modalities=["calendar"],
            egress_allowed=CLOUD_EGRESS_ALLOWED,
            limit=100,
            order="asc",
        )
        cal_events = [e for e in cal_win["events"] if e.device_id == enabled_cal["device_id"]]
        matching_events = [ev for ev in cal_events if ev.end_at >= now_ts and ev.start_at <= horizon_12h]
        matching_events.sort(key=lambda ev: (bool(ev.facets.get("all_day")), ev.start_at))
        for ev in matching_events[:20]:
            all_day = bool(ev.facets.get("all_day"))
            upcoming_events.append({
                "id": str(ev.facets.get("record_id") or ev.id),
                "title": ev.title or "(无标题日程)",
                "source_name": str(ev.facets.get("calendar_name") or ""),
                "all_day": all_day,
                "start": ev.start_at,
                "end": ev.end_at,
                "start_local": _fmt_hm(ev.start_at, tz) if not all_day else _dt.datetime.fromtimestamp(ev.start_at, tz).strftime("%Y-%m-%d"),
                "end_local": _fmt_hm(ev.end_at, tz) if not all_day else _dt.datetime.fromtimestamp(ev.end_at, tz).strftime("%Y-%m-%d"),
                "starts_in_minutes": round((ev.start_at - now_ts) / 60.0, 1),
                "ongoing": ev.start_at <= now_ts <= ev.end_at,
            })

        later_events = [ev for ev in cal_events if horizon_12h < ev.start_at <= horizon_36h]
        later_events.sort(key=lambda ev: (bool(ev.facets.get("all_day")), ev.start_at))
        for ev in later_events[:15]:
            all_day = bool(ev.facets.get("all_day"))
            extended_events.append({
                "id": str(ev.facets.get("record_id") or ev.id),
                "title": ev.title or "(无标题日程)",
                "source_name": str(ev.facets.get("calendar_name") or ""),
                "all_day": all_day,
                "start": ev.start_at,
                "end": ev.end_at,
                "start_local": _fmt_iso(ev.start_at, tz) if not all_day else _dt.datetime.fromtimestamp(ev.start_at, tz).strftime("%Y-%m-%d"),
                "end_local": _fmt_iso(ev.end_at, tz) if not all_day else _dt.datetime.fromtimestamp(ev.end_at, tz).strftime("%Y-%m-%d"),
                "starts_in_hours": round((ev.start_at - now_ts) / 3600.0, 1),
            })

    enabled_rem = next((d for d in reminder_meta if d.get("state") == "enabled"), None)
    due_reminders: list[dict] = []
    if enabled_rem is not None:
        rem_win = ss.query_window(
            0.0,
            now_ts + 365 * 86400,
            modalities=["reminder"],
            egress_allowed=CLOUD_EGRESS_ALLOWED,
            limit=100,
            order="asc",
        )
        rem_events = [e for e in rem_win["events"] if e.device_id == enabled_rem["device_id"]]
        rem_events.sort(
            key=lambda ev: (
                0 if (ev.facets.get("has_due") and ev.start_at <= now_ts + 36 * 3600) else (1 if ev.facets.get("has_due") else 2),
                ev.start_at if ev.facets.get("has_due") else float("inf"),
                str(ev.facets.get("record_id") or ev.id),
            )
        )
        for ev in rem_events[:10]:
            has_due = bool(ev.facets.get("has_due"))
            due_ts = ev.start_at if has_due else None
            due_reminders.append({
                "id": str(ev.facets.get("record_id") or ev.id),
                "title": ev.title or "(无标题提醒)",
                "source_name": str(ev.facets.get("list_name") or ""),
                "due_at": due_ts,
                "due_local": _fmt_iso(due_ts, tz) if due_ts is not None else None,
                "due_in_hours": round((due_ts - now_ts) / 3600.0, 1) if due_ts is not None else None,
                "overdue": bool(due_ts is not None and due_ts < now_ts),
            })

    today_todos = _load_open_today_todos(data_dir, now_ts, limit=16, tz=tz)

    schedule = {
        "calendar_state": enabled_cal["state"] if enabled_cal else (calendar_meta[0]["state"] if calendar_meta else "not_synced"),
        "reminders_state": enabled_rem["state"] if enabled_rem else (reminder_meta[0]["state"] if reminder_meta else "not_synced"),
        "upcoming_events": upcoming_events,
        "extended_events": extended_events,
        "due_reminders": due_reminders,
        "today_todos": today_todos,
    }

    # 6. Ambient Acoustics (recent 45 min)
    ambient_acoustics = None
    recent_ac_chunks = query_acoustic_chunks(
        store.db,
        since_ts=now_ts - 45 * 60,
        until_ts=now_ts + 60,
        limit=45,
    )
    if recent_ac_chunks:
        agg_ac = aggregate_acoustic_tags([c["acoustic"] for c in recent_ac_chunks])
        if agg_ac:
            latest_end = max(float(c["end_at"]) for c in recent_ac_chunks)
            ac_age = round(max(0.0, now_ts - latest_end), 1)
            ambient_acoustics = {
                "engine": agg_ac["engine"],
                "chunk_count": agg_ac["chunk_count"],
                "silent_chunk_count": sum(1 for c in recent_ac_chunks if c.get("vad_status") == "silent"),
                "latest_end_at": latest_end,
                "latest_local": _fmt_hm(latest_end, tz),
                "age_seconds": ac_age,
                "stale": ac_age > 1800,
                "speech_ratio": agg_ac["speech_ratio"],
                "music_ratio": agg_ac["music_ratio"],
                "bgm_dominant": agg_ac["bgm_dominant"],
                "media_likely": agg_ac["media_likely"],
                "scene_hints": agg_ac["scene_hints"],
                "tags": agg_ac["tags"][:6],
            }

    # 7. Recent Mac Screen Activity (last 10 min, <= 400 chars summary)
    recent_screen = _read_recent_screen(ss, now_ts, tz)

    concise_summary = _build_concise_summary(
        devices=devices,
        mobility=mobility_and_place,
        body=body_and_sleep,
        schedule=schedule,
        ambient_acoustics=ambient_acoustics,
        recent_screen=recent_screen,
        now_ts=now_ts,
    )

    return {
        "clock": clock,
        "devices": devices,
        "mobility_and_place": mobility_and_place,
        "body_and_sleep": body_and_sleep,
        "schedule": schedule,
        "ambient_acoustics": ambient_acoustics,
        "recent_screen": recent_screen,
        "concise_summary": concise_summary,
    }

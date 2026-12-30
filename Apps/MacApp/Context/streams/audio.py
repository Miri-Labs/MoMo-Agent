"""Audio modality ingestor & reader: projects segmented audio transcripts into StreamStore."""
from __future__ import annotations

import datetime as _dt
import json
import re
import time
from typing import Any, Literal, Sequence

from audio_pipeline import aggregate_acoustic_tags, format_acoustic_cue, parse_acoustic_tags_json, query_acoustic_chunks
from stream_store import CLOUD_EGRESS_ALLOWED, EgressPolicy, StreamEventWrite, StreamStore
from timeline_events import clean_span_body
from transcript_speakers import classify_transcript_span

AUDIO_ROUTING_FLAGS = frozenset({"search", "situational", "dream", "pulse", "realtime"})
_LIVE_SETTLE_SECONDS = 300.0
_ANON_PREFIX_RE = re.compile(r"^\[[^\]]{1,24}\]\s*")
_DISPLAY_LINE_RE = re.compile(r"^\[(?:\d{2}:\d{2}\s+)?([^\]]+)\]\s*(.*)$")
_ROLE_TO_CODE = {"owner": "o", "contact": "c", "unattributed": "u"}
_CODE_TO_ROLE = {"o": "owner", "c": "contact", "u": "unattributed"}


def _format_hhmm(ts: float, tz_offset: int | None) -> str:
    if isinstance(tz_offset, int) and -64800 <= tz_offset <= 64800:
        tz = _dt.timezone(_dt.timedelta(seconds=tz_offset))
    else:
        tz = _dt.datetime.fromtimestamp(ts).astimezone().tzinfo or _dt.timezone.utc
    return _dt.datetime.fromtimestamp(ts, tz).strftime("%H:%M")


def _build_segment_text_and_canonical(
    spans: list[dict[str, Any]],
    tz_offset: int | None,
) -> tuple[str, str, list[dict[str, Any]], bool, list[list[Any]]]:
    display_lines: list[str] = []
    canonical_lines: list[str] = []
    turn_meta: list[list[Any]] = []
    actor_map: dict[str, dict[str, Any]] = {}
    has_owner = False

    for sp in spans:
        cleaned_raw = clean_span_body(str(sp.get("text") or ""))
        if not cleaned_raw:
            continue
        sp_clean = sp if cleaned_raw == sp.get("text") else {**sp, "text": cleaned_raw}
        speaker, is_owner, parsed_body = classify_transcript_span(sp_clean)
        if is_owner is True:
            role = "owner"
            has_owner = True
            label = speaker or "我"
        elif is_owner is False and speaker:
            role = "contact"
            label = speaker
        else:
            role = "unattributed"
            label = speaker or "未标注"

        label = " ".join(label.splitlines()).strip() or "未标注"
        body_no_prefix = clean_span_body(parsed_body)
        if role == "unattributed" and sp.get("speaker_attribution_excluded") is True and _ANON_PREFIX_RE.match(body_no_prefix):
            body_no_prefix = _ANON_PREFIX_RE.sub("", body_no_prefix, count=1).lstrip()
        body_no_prefix = " ".join(body_no_prefix.splitlines()).strip()
        if not body_no_prefix:
            continue

        rec_at = float(sp.get("recorded_at") or 0.0)
        sp_end = float(sp.get("end_at") or (rec_at + max(1.5, len(body_no_prefix) * 0.22)))
        hm = _format_hhmm(rec_at, tz_offset) if rec_at > 0 else ""
        display_lines.append(f"[{hm} {label}] {body_no_prefix}" if hm else f"[{label}] {body_no_prefix}")
        turn_meta.append([round(rec_at, 3), round(max(rec_at, sp_end), 3), _ROLE_TO_CODE[role], label, str(sp.get("id") or "")])

        # Strip volatile anonymous diarization IDs from canonical hash basis so cluster renumbering
        # does not spuriously bump content_hash, while real speaker confirmations still trigger updates.
        if role == "unattributed":
            canonical_lines.append(f"{int(rec_at)}:{body_no_prefix}")
        else:
            canonical_lines.append(f"{int(rec_at)}:{role}:{label}:{body_no_prefix}")

        actor_key = f"{role}:{label}"
        entry = actor_map.get(actor_key)
        if entry is None:
            actor_map[actor_key] = {"name": label, "role": role, "spans": 1}
        else:
            entry["spans"] += 1

    actors = sorted(
        actor_map.values(),
        key=lambda a: (0 if a["role"] != "unattributed" else 1, -a["spans"], a["name"]),
    )
    return "\n".join(display_lines), "\n".join(canonical_lines), actors, has_owner, turn_meta


def build_audio_events_for_source(
    context_store,
    source_id: str,
    *,
    now: float | None = None,
) -> tuple[list[StreamEventWrite], bool]:
    """Build normalized segment StreamEventWrites for one audio source row. Returns `(events, is_deleted)`."""
    row = context_store.db.execute("SELECT * FROM sources WHERE id=?", (source_id,)).fetchone()
    if row is None or int(row["deleted"] or 0) == 1:
        return [], True
    cols = set(row.keys())
    payload = json.loads(row["payload"]) if ("payload" in cols and row["payload"]) else {}
    raw_spans = payload.get("spans") or []
    if not raw_spans:
        return [], False

    excluded_row = None
    if context_store.db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='memory_exclusions'").fetchone():
        excluded_row = context_store.db.execute(
            "SELECT 1 FROM memory_exclusions WHERE source_id=?", (source_id,)
        ).fetchone()
    is_excluded = excluded_row is not None

    effective_spans = context_store._apply_speaker_overrides(source_id, raw_spans)
    groups, _, _ = context_store.segment_source_spans(source_id, effective_spans, overrides_applied=True)
    if not groups:
        return [], False

    ref_now = time.time() if now is None else float(now)
    session_id = str(payload.get("session_id") or source_id.split("/")[-1])
    device_id = str(payload.get("device_id") or (row["owner"] if "owner" in cols else "") or "")
    row_version = int((row["version"] if "version" in cols else payload.get("version")) or 1)
    row_generation = int((row["generation"] if "generation" in cols else payload.get("generation")) or 0)
    row_revision = str(row["revision"]) if "revision" in cols else ""
    source_title = str(payload.get("title") or "").strip()
    channel = "mac_audio" if payload.get("transcribed_on_mac") else "watch_audio"

    events: list[StreamEventWrite] = []
    for idx, g in enumerate(groups):
        g_spans = g.get("spans") or []
        if not g_spans:
            continue
        start_at = float(g["recorded_at"])
        end_at = max(start_at, float(g["end_at"]))
        tz_off = g.get("timezone_offset")
        if type(tz_off) is not int or not -64800 <= tz_off <= 64800:
            tz_off = None

        text, canonical_key, actors, has_owner, turn_meta = _build_segment_text_and_canonical(g_spans, tz_off)
        if not text.strip():
            continue

        first_span_id = str(g["first_span_id"])
        last_span_id = str(g.get("last_span_id") or g_spans[-1]["id"])
        boundary_complete = not (idx == len(groups) - 1 and (ref_now - end_at) < _LIVE_SETTLE_SECONDS)

        tags: list[str] = []
        scene = g.get("scene")
        if isinstance(scene, str) and scene:
            tags.append(f"scene:{scene}")
        media_likely = False
        bgm_dominant = False
        acoustic_labels: list[str] = []
        acoustic_cue = ""
        try:
            ac_chunks = query_acoustic_chunks(context_store.db, since_ts=start_at - 30.0, until_ts=end_at + 30.0, limit=30)
            agg = aggregate_acoustic_tags([c["acoustic"] for c in ac_chunks]) if ac_chunks else parse_acoustic_tags_json(payload.get("acoustic_tags"))
            if agg:
                media_likely = bool(agg.get("media_likely"))
                bgm_dominant = bool(agg.get("bgm_dominant"))
                acoustic_cue = format_acoustic_cue(agg, max_hints=3) or ""
                if media_likely:
                    tags.append("media_likely")
                if bgm_dominant:
                    tags.append("bgm_dominant")
                for t_item in (agg.get("tags") or [])[:5]:
                    lbl = str(t_item.get("label") or "").strip()
                    if lbl:
                        acoustic_labels.append(lbl)
                        tags.append(lbl)
        except Exception:
            pass

        stable_actors = tuple(
            {"name": "未标注", "role": "unattributed", "spans": a["spans"]} if a["role"] == "unattributed" else a
            for a in actors
        )
        span_ids = [str(sp["id"]) for sp in g_spans if sp.get("id")]
        event_id = f"audio:{source_id}:{first_span_id}"
        origin_ref = (
            f"momoagent://source/{session_id}/{first_span_id}"
            f"?version={row_version}&generation={row_generation}&source={source_id}&end={last_span_id}"
        )
        seg_title = source_title or f"录音片段 {_format_hhmm(start_at, tz_off)}–{_format_hhmm(end_at, tz_off)}"

        events.append(StreamEventWrite(
            id=event_id,
            modality="audio",
            channel=channel,
            device_id=device_id,
            start_at=start_at,
            end_at=end_at,
            timezone_offset=tz_off,
            boundary_complete=boundary_complete,
            title=seg_title,
            text=text,
            actors=stable_actors,
            tags=tuple(dict.fromkeys(tags)),
            facets={
                "source_id": source_id,
                "source_title": source_title,
                "source_revision": row_revision,
                "session_id": session_id,
                "version": row_version,
                "generation": row_generation,
                "first_span_id": first_span_id,
                "last_span_id": last_span_id,
                "span_ids": span_ids[:400],
                "span_count": len(span_ids),
                "turn_meta": turn_meta,
                "has_owner_speech": has_owner,
                "scene": scene or "",
                "acoustic_tags": acoustic_labels,
                "acoustic_cue": acoustic_cue,
                "media_likely": media_likely,
                "bgm_dominant": bgm_dominant,
                "chapters": g.get("chapters") or [],
            },
            origin_ref=origin_ref,
            trust_level="observed_ambient",
            egress_policy="cloud_ok",
            routing_flags=AUDIO_ROUTING_FLAGS,
            canonical_content_key=canonical_key,
            excluded=is_excluded,
            excluded_reason="legacy_memory_exclusion" if is_excluded else "",
        ))
    return events, False


def publish_audio_source(
    context_store,
    stream_store: StreamStore,
    source_id: str,
    *,
    now: float | None = None,
) -> list[tuple[str, int, str]]:
    """Atomically publish or update all normalized segments for `source_id` in StreamStore."""
    events, is_deleted = build_audio_events_for_source(context_store, source_id, now=now)
    with stream_store.write():
        existing_ids = stream_store.active_ids_by_prefix(f"audio:{source_id}:", modality="audio")
        if is_deleted:
            if not existing_ids:
                return []
            deleted = stream_store.soft_delete_events(existing_ids)
            return [(eid, seq, "tombstoned") for eid, seq in deleted]
        return stream_store.replace_events(existing_ids, events)


def tombstone_audio_source(
    stream_store: StreamStore,
    source_id: str,
    *,
    reason: str = "user_forget",
) -> int:
    """Exclude all stream events belonging to an audio source_id."""
    existing_ids = stream_store.active_ids_by_prefix(f"audio:{source_id}:", modality="audio")
    return sum(1 for eid in existing_ids if stream_store.exclude_event(eid, reason=reason))


def iter_audio_stream_turns(
    stream_store: StreamStore,
    *,
    since: float | None = None,
    until: float | None = None,
    egress_allowed: Sequence[EgressPolicy] = CLOUD_EGRESS_ALLOWED,
    limit: int = 2000,
    order: Literal["asc", "desc"] = "asc",
) -> list[dict[str, Any]]:
    """Read timestamped speech turns from normalized audio StreamEvents (no raw `sources` SQL).

    When `order="desc"`, the newest `limit` segments are fetched first so bounded lookbacks never
    drop recent recordings, and turns are still returned in chronological ascending order.
    """
    q_start = float(since) if since is not None else 0.0
    q_end = float(until) if until is not None else 4_102_444_800.0
    events = []
    cursor: str | None = None
    remaining = max(1, int(limit))
    while remaining > 0:
        page_limit = min(500, remaining)
        page = stream_store.query_window(
            q_start, q_end, modalities=["audio"], egress_allowed=egress_allowed,
            limit=page_limit, cursor=cursor, order=order,
        )
        batch = page["events"]
        events.extend(batch)
        remaining -= len(batch)
        cursor = page.get("next_cursor")
        if not cursor or len(batch) < page_limit:
            break
    if order == "desc":
        events.reverse()

    turns: list[dict[str, Any]] = []
    for ev in events:
        f = ev.facets if isinstance(ev.facets, dict) else {}
        source_id = str(f.get("source_id") or ev.id)
        source_title = str(f.get("source_title") or "")
        session_id = str(f.get("session_id") or "")
        version = int(f.get("version") or 1)
        generation = int(f.get("generation") or 0)
        acoustic_cue = str(f.get("acoustic_cue") or "")
        bgm_dominant = bool(f.get("bgm_dominant"))
        lines = (ev.text or "").splitlines()
        turn_meta = f.get("turn_meta")

        if isinstance(turn_meta, list) and len(turn_meta) == len(lines):
            for line, meta_row in zip(lines, turn_meta):
                if not isinstance(meta_row, list) or len(meta_row) < 5:
                    continue
                rec_at = float(meta_row[0])
                if (since is not None and rec_at < since) or (until is not None and rec_at > until):
                    continue
                meta_label = str(meta_row[3] or "")
                stripped_line = line.strip()
                prefix_match = (
                    re.match(rf"^\[(?:\d{{2}}:\d{{2}}\s+)?{re.escape(meta_label)}\]\s*(.*)$", stripped_line)
                    if meta_label
                    else None
                )
                if prefix_match:
                    body = prefix_match.group(1).strip()
                else:
                    m = _DISPLAY_LINE_RE.match(stripped_line)
                    body = m.group(2).strip() if m else stripped_line
                if not body:
                    continue
                role = _CODE_TO_ROLE.get(str(meta_row[2]), "unattributed")
                turns.append({
                    "source_id": source_id,
                    "source_title": source_title,
                    "session_id": session_id,
                    "version": version,
                    "generation": generation,
                    "span_id": str(meta_row[4]),
                    "recorded_at": rec_at,
                    "end_at": float(meta_row[1]),
                    "speaker": meta_label,
                    "role": role,
                    "is_owner": True if role == "owner" else (False if role == "contact" else None),
                    "text": body,
                    "acoustic_cue": acoustic_cue,
                    "bgm_dominant": bgm_dominant,
                })
        else:
            # Fallback for audio StreamEvents without structured `turn_meta`.
            owner_names = {str(a.get("name") or "") for a in ev.actors if isinstance(a, dict) and a.get("role") == "owner"}
            contact_names = {str(a.get("name") or "") for a in ev.actors if isinstance(a, dict) and a.get("role") == "contact"}
            rec_at = ev.start_at
            if (since is not None and rec_at < since) or (until is not None and rec_at > until):
                continue
            for idx, raw_line in enumerate(lines):
                m = _DISPLAY_LINE_RE.match(raw_line.strip())
                label = m.group(1).strip() if m else ""
                body = m.group(2).strip() if m else raw_line.strip()
                if not body:
                    continue
                if label in owner_names or label == "我":
                    role = "owner"
                elif label in contact_names or (label and label != "未标注"):
                    role = "contact"
                else:
                    role = "unattributed"
                turns.append({
                    "source_id": source_id,
                    "source_title": source_title,
                    "session_id": session_id,
                    "version": version,
                    "generation": generation,
                    "span_id": f"{ev.id}:{idx}",
                    "recorded_at": rec_at,
                    "end_at": ev.end_at,
                    "speaker": label,
                    "role": role,
                    "is_owner": True if role == "owner" else (False if role == "contact" else None),
                    "text": body,
                    "acoustic_cue": acoustic_cue,
                    "bgm_dominant": bgm_dominant,
                })
    return turns

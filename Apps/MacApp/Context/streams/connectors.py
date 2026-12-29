"""External connectors (Feishu IM/Docs & Email) modality ingestor & reader backed directly by StreamStore."""
from __future__ import annotations

from collections import defaultdict
import datetime as _dt
import json
import re
from typing import Any, Iterable, Literal, Sequence

from stream_store import ALL_EGRESS_POLICIES, CLOUD_EGRESS_ALLOWED, EgressPolicy, StreamEvent, StreamEventWrite, StreamStore

IM_BUCKET_SECONDS = 900  # Group IM messages per thread into 15-minute semantic segments.
IM_ROUTING_FLAGS = frozenset({"search", "situational", "dream", "pulse"})
DOC_EMAIL_ROUTING_FLAGS = frozenset({"search", "dream", "pulse"})
_IM_LINE_RE = re.compile(r"^\[(\d{2}:\d{2})\s+([^\]]+)\]\s*(.*)$")
_FEISHU_IM_TYPES = frozenset({"feishu_message", "message", "im", "chat"})


def _parse_metadata(raw: Any) -> dict[str, Any]:
    if isinstance(raw, dict):
        return dict(raw)
    if isinstance(raw, str) and raw.strip():
        try:
            obj = json.loads(raw)
            if isinstance(obj, dict):
                return obj
        except Exception:
            pass
    return {}


def _is_feishu_im(connector: str, item_type: str) -> bool:
    return connector == "feishu" and item_type in _FEISHU_IM_TYPES


def is_bot_or_system_im(connector: str, item_type: str, sender: str, meta: dict[str, Any]) -> bool:
    if not _is_feishu_im(connector, item_type):
        return False
    sid = str(meta.get("sender_id") or sender or "").strip().lower()
    mtype = str(meta.get("msg_type") or "").strip().lower()
    stype = str(meta.get("sender_type") or "").strip().lower()
    return sid.startswith("cli_") or mtype in ("interactive", "system") or (bool(stype) and stype != "user")


def _record_visibility(connector: str, item_type: str, sender: str, meta: dict[str, Any]) -> str:
    """Return 'drop', 'archive', or 'live' for a connector record."""
    policy_action = str(meta.get("policy_action") or "").strip().lower()
    if policy_action == "drop":
        return "drop"
    if policy_action == "archive_only" or is_bot_or_system_im(connector, item_type, sender, meta):
        return "archive"
    return "live"


def _is_self_sender(sender: str, meta: dict[str, Any]) -> bool:
    return bool(meta.get("is_self") or meta.get("from_self") or meta.get("sender_is_owner")) or sender.startswith(("我（", "我("))


def _canonical_record(rec: dict[str, Any]) -> dict[str, Any]:
    meta = _parse_metadata(rec.get("metadata"))
    occ = float(rec.get("occurred_at") or rec.get("ts") or rec.get("updated_at") or 0.0)
    return {
        "id": str(rec.get("id") or "").strip(),
        "connector": str(rec.get("connector") or "").strip().lower(),
        "item_type": str(rec.get("item_type") or "").strip().lower(),
        "thread_id": str(rec.get("thread_id") or "").strip(),
        "title": str(rec.get("title") or "").strip(),
        "sender": str(rec.get("sender") or "").strip(),
        "channel": str(rec.get("channel") or "").strip(),
        "content": str(rec.get("content") or ""),
        "occurred_at": occ,
        "updated_at": float(rec.get("updated_at") or occ),
        "metadata": meta,
    }


def _im_bucket_event_id(tid: str, bucket: int, *, archived: bool) -> str:
    return f"im:feishu:{tid}:{bucket}:archive" if archived else f"im:feishu:{tid}:{bucket}"


def _single_event_id(connector: str, item_type: str, item_id: str) -> str:
    is_email = connector == "email" or item_type == "email"
    return f"{'email' if is_email else 'doc'}:{connector}:{item_id}"


def _build_feishu_im_events(records: list[dict[str, Any]]) -> list[StreamEventWrite]:
    buckets: dict[tuple[str, int, bool], list[dict[str, Any]]] = defaultdict(list)
    for raw in records:
        rec = _canonical_record(raw)
        vis = _record_visibility("feishu", rec["item_type"], rec["sender"], rec["metadata"])
        if vis == "drop":
            continue
        tid = rec["thread_id"] or rec["channel"] or rec["id"] or "default"
        buckets[(tid, int(rec["occurred_at"] // IM_BUCKET_SECONDS), vis == "archive")].append(rec)

    events: list[StreamEventWrite] = []
    for (tid, bucket, archived), msgs in buckets.items():
        msgs.sort(key=lambda m: (m["occurred_at"], m["id"]))
        start_at = msgs[0]["occurred_at"]
        end_at = max(start_at, msgs[-1]["occurred_at"])
        channel_name = msgs[-1]["channel"] or msgs[0]["channel"] or tid
        raw_title = msgs[-1]["title"] or msgs[0]["title"]

        lines, entries, actors_map = [], [], {}
        all_self, addressed, owner_replied, unresolved = True, False, False, False
        chat_mode = chat_type = ""

        for m in msgs:
            meta = m["metadata"]
            sender = m["sender"] or "未知"
            is_self = _is_self_sender(sender, meta)
            all_self &= is_self
            owner_replied |= is_self
            addressed |= bool(meta.get("mentioned_owner") or meta.get("addressed_to_owner") or meta.get("is_p2p"))
            unresolved |= bool(meta.get("unresolved"))
            chat_mode = chat_mode or str(meta.get("chat_mode") or "")
            chat_type = chat_type or str(meta.get("chat_type") or "").lower()

            role = "owner" if is_self else "contact"
            actors_map.setdefault(f"{role}:{sender}", {"name": sender, "role": role})
            body = m["content"].strip()
            occ = m["occurred_at"]
            if body:
                hm = _dt.datetime.fromtimestamp(occ).astimezone().strftime("%H:%M")
                lines.append(f"[{hm} {sender}] {body}")
            entries.append({
                "id": m["id"],
                "item_type": m["item_type"] or "feishu_message",
                "thread_id": m["thread_id"],
                "title": m["title"],
                "channel": m["channel"],
                "sender": m["sender"],
                "sender_id": str(meta.get("sender_id") or "").strip(),
                "is_self": is_self,
                "ts": occ,
                "updated_at": m["updated_at"],
                "content": m["content"],
                "metadata": meta,
            })

        if not entries:
            continue
        if not chat_mode:
            non_self = sum(1 for k in actors_map if k.startswith("contact:"))
            chat_mode = "p2p" if non_self <= 1 else ("small_group" if non_self <= 8 else "large_group")

        first_id = msgs[0]["id"] or f"b{bucket}"
        events.append(StreamEventWrite(
            id=_im_bucket_event_id(tid, bucket, archived=archived),
            modality="im",
            channel="feishu_im",
            start_at=start_at,
            end_at=end_at,
            boundary_complete=True,
            title=f"飞书 · {channel_name}" if channel_name else "飞书消息",
            text="\n".join(lines) if lines else (raw_title or channel_name or first_id),
            actors=tuple(actors_map.values()),
            tags=tuple(p for p in ("feishu", chat_mode, "archive_only" if archived else "") if p),
            facets={
                "connector": "feishu",
                "item_type": msgs[-1]["item_type"] or "feishu_message",
                "thread_id": tid,
                "title": raw_title,
                "channel_name": channel_name,
                "chat_type": chat_type,
                "chat_mode": chat_mode,
                "archived": archived,
                "message_count": len(entries),
                "item_ids": [e["id"] for e in entries[:60]],
                "messages": entries,
                "addressed_to_owner": addressed,
                "owner_replied": owner_replied,
                "unresolved": unresolved,
            },
            origin_ref=f"momoagent://connector/feishu/{tid}/{first_id}",
            trust_level="self_authored" if all_self else "observed_ambient",
            egress_policy="local_only" if archived else "cloud_ok",
            routing_flags=frozenset() if archived else IM_ROUTING_FLAGS,
        ))
    return events


def _build_single_connector_event(raw: dict[str, Any]) -> StreamEventWrite | None:
    rec = _canonical_record(raw)
    connector, item_type, item_id = rec["connector"], rec["item_type"], rec["id"]
    if not connector or not item_id or rec["occurred_at"] <= 0:
        return None
    meta = rec["metadata"]
    vis = _record_visibility(connector, item_type, rec["sender"], meta)
    if vis == "drop":
        return None
    archived = vis == "archive"
    is_self = _is_self_sender(rec["sender"], meta)
    is_email = connector == "email" or item_type == "email"
    title, sender, channel_name, content = rec["title"], rec["sender"], rec["channel"], rec["content"]
    stripped = content.strip()
    text = (
        ((f"主题: {title}\n发件人: {sender}\n" if (title or sender) else "") + stripped).strip()
        if is_email
        else (f"{title}\n\n{stripped}".strip() if (title and not stripped.startswith(title)) else (stripped or title))
    )
    if not text:
        text = title or channel_name or item_id
    eff_type = item_type or ("email" if is_email else "doc")
    facets: dict[str, Any] = {
        "connector": connector,
        "item_type": eff_type,
        "item_id": item_id,
        "thread_id": rec["thread_id"],
        "title": title,
        "channel_name": channel_name,
        "sender": sender,
        "sender_id": str(meta.get("sender_id") or "").strip(),
        "is_self": is_self,
        "raw_content": content,
        "content_preview": content[:400],
        "updated_at": rec["updated_at"],
        "metadata": meta,
        "archived": archived,
        **({"chat_type": str(meta.get("chat_type") or "").lower(), "addressed_to_owner": bool(meta.get("addressed_to_owner", True)), "from_addr": sender}
           if is_email else {"url": str(meta.get("url") or "")}),
    }
    return StreamEventWrite(
        id=_single_event_id(connector, eff_type, item_id),
        modality="email" if is_email else "doc",  # type: ignore[arg-type]
        channel="email" if is_email else f"{connector}_doc",
        start_at=rec["occurred_at"],
        end_at=rec["occurred_at"],
        boundary_complete=True,
        title=title or channel_name or item_id,
        text=text,
        actors=({"name": sender, "role": "owner" if is_self else "contact"},) if sender else (),
        tags=tuple(p for p in (connector, eff_type, "archive_only" if archived else "") if p),
        facets=facets,
        origin_ref=f"momoagent://connector/{connector}/{item_id}" if (is_email and connector == "email") else f"momoagent://connector/{connector}/doc/{item_id}",
        trust_level="self_authored" if is_self else "observed_ambient",
        egress_policy="local_only" if archived else "cloud_ok",
        routing_flags=frozenset() if archived else DOC_EMAIL_ROUTING_FLAGS,
    )


def _build_connector_events(records: list[dict[str, Any]]) -> list[StreamEventWrite]:
    feishu_msgs, other_events = [], []
    for rec in records:
        connector = str(rec.get("connector") or "").strip().lower()
        item_type = str(rec.get("item_type") or "").strip().lower()
        if not connector or not str(rec.get("id") or "").strip():
            continue
        if _is_feishu_im(connector, item_type):
            feishu_msgs.append(rec)
        elif (ev := _build_single_connector_event(rec)) is not None:
            other_events.append(ev)
    return [*_build_feishu_im_events(feishu_msgs), *other_events]


def _unpack_event_records(ev: StreamEvent) -> list[dict[str, Any]]:
    f = ev.facets if isinstance(ev.facets, dict) else {}
    connector = str(f.get("connector") or ("email" if ev.modality == "email" else "feishu")).lower()
    if ev.modality == "im":
        raw_msgs = f.get("messages")
        if isinstance(raw_msgs, list) and raw_msgs:
            out = []
            for m in raw_msgs:
                if not isinstance(m, dict):
                    continue
                meta = _parse_metadata(m.get("metadata"))
                if "is_self" not in meta and "is_self" in m:
                    meta["is_self"] = bool(m["is_self"])
                if "sender_id" not in meta and m.get("sender_id"):
                    meta["sender_id"] = str(m["sender_id"])
                out.append({
                    "id": str(m.get("id") or f"{ev.id}:{m.get('ts', ev.start_at)}"),
                    "connector": connector,
                    "item_type": str(m.get("item_type") or f.get("item_type") or "feishu_message"),
                    "thread_id": str(m.get("thread_id") if m.get("thread_id") is not None else (f.get("thread_id") or "")),
                    "title": str(m.get("title") if m.get("title") is not None else (f.get("title") or ev.title or "")),
                    "sender": str(m.get("sender") or ""),
                    "channel": str(m.get("channel") if m.get("channel") is not None else (f.get("channel_name") or "")),
                    "content": str(m.get("content") or ""),
                    "occurred_at": float(m.get("ts") if m.get("ts") is not None else ev.start_at),
                    "updated_at": float(m.get("updated_at") if m.get("updated_at") is not None else ev.updated_at),
                    "metadata": meta,
                })
            return out
        # Fallback for hand-seeded IM StreamEvents without structured `messages`.
        owner_names = {str(a.get("name") or "") for a in ev.actors if isinstance(a, dict) and a.get("role") == "owner"}
        fallback = []
        for idx, line in enumerate((ev.text or "").splitlines()):
            if match := _IM_LINE_RE.match(line.strip()):
                sender = match.group(2).strip()
                fallback.append({
                    "id": f"{ev.id}:{idx}",
                    "connector": connector,
                    "item_type": str(f.get("item_type") or "feishu_message"),
                    "thread_id": str(f.get("thread_id") or ""),
                    "title": str(f.get("title") or ev.title or ""),
                    "sender": sender,
                    "channel": str(f.get("channel_name") or ""),
                    "content": match.group(3).strip(),
                    "occurred_at": ev.start_at,
                    "updated_at": ev.updated_at,
                    "metadata": {"is_self": sender in owner_names or sender.startswith(("我（", "我("))},
                })
        return fallback

    meta = _parse_metadata(f.get("metadata"))
    sender = str(f.get("sender") or f.get("from_addr") or "").strip()
    if not sender and ev.actors and isinstance(ev.actors[0], dict):
        sender = str(ev.actors[0].get("name") or "").strip()
    return [{
        "id": str(f.get("item_id") or ev.id),
        "connector": connector,
        "item_type": str(f.get("item_type") or ev.modality),
        "thread_id": str(f.get("thread_id") or ""),
        "title": str(f.get("title") if f.get("title") is not None else (ev.title or "")),
        "sender": sender,
        "channel": str(f.get("channel_name") or ""),
        "content": str(f.get("raw_content") if f.get("raw_content") is not None else (f.get("content_preview") or ev.text or "")),
        "occurred_at": ev.start_at,
        "updated_at": float(f.get("updated_at") if f.get("updated_at") is not None else ev.updated_at),
        "metadata": meta,
    }]


def _same_record_content(a: dict[str, Any], b: dict[str, Any]) -> bool:
    return (
        a["title"] == b["title"]
        and a["sender"] == b["sender"]
        and a["channel"] == b["channel"]
        and a["content"] == b["content"]
        and abs(float(a["occurred_at"]) - float(b["occurred_at"])) < 1.0
        and json.dumps(a["metadata"], ensure_ascii=False, sort_keys=True)
        == json.dumps(b["metadata"], ensure_ascii=False, sort_keys=True)
    )


def _load_bucket_records(stream_store: StreamStore, event_ids: Sequence[str]) -> list[dict[str, Any]]:
    records: list[dict[str, Any]] = []
    for ev in stream_store.get_events_by_ids(event_ids, egress_allowed=ALL_EGRESS_POLICIES):
        for rec in _unpack_event_records(ev):
            records.append(_canonical_record(rec))
    return records


def upsert_connector_item(stream_store: StreamStore, record: dict[str, Any]) -> bool:
    """O(1) idempotent atomic upsert of a single connector item directly into StreamStore."""
    rec = _canonical_record(record)
    connector, item_type, item_id = rec["connector"], rec["item_type"], rec["id"]
    if not connector or not item_id:
        return False

    if _is_feishu_im(connector, item_type):
        tid = rec["thread_id"] or rec["channel"] or item_id or "default"
        bucket = int(rec["occurred_at"] // IM_BUCKET_SECONDS)
        b_ids = (_im_bucket_event_id(tid, bucket, archived=False), _im_bucket_event_id(tid, bucket, archived=True))
        vis = _record_visibility("feishu", item_type, rec["sender"], rec["metadata"])
        with stream_store.write():
            existing = _load_bucket_records(stream_store, b_ids)
            prev = next((r for r in existing if r["id"] == item_id), None)
            if prev is not None and _same_record_content(prev, rec):
                return False

            # If the message shifted into a different 15-min bucket or thread_id, remove it from any prior bucket.
            relocated = False
            if prev is None:
                needle = json.dumps(item_id, ensure_ascii=False)
                other_rows = stream_store.db.execute(
                    "SELECT id FROM stream_events "
                    "WHERE modality='im' AND deleted=0 AND excluded=0 AND id NOT IN (?, ?) AND instr(facets_json, ?) > 0",
                    (b_ids[0], b_ids[1], needle),
                ).fetchall()
                for row in other_rows:
                    old_eid = str(row["id"])
                    old_recs = _load_bucket_records(stream_store, (old_eid,))
                    kept = [r for r in old_recs if r["id"] != item_id]
                    if len(kept) != len(old_recs):
                        relocated = True
                        stream_store.replace_events((old_eid,), _build_feishu_im_events(kept))

            if vis == "drop" and prev is None and not relocated:
                return False

            merged = [r for r in existing if r["id"] != item_id]
            if vis != "drop":
                merged.append(rec)
            stream_store.replace_events(b_ids, _build_feishu_im_events(merged))
            return True

    eid = _single_event_id(connector, item_type, item_id)
    ev = _build_single_connector_event(rec)
    with stream_store.write():
        if ev is None:
            return bool(stream_store.soft_delete_events([eid]))
        existing = _load_bucket_records(stream_store, (eid,))
        if existing and _same_record_content(existing[0], rec):
            return False
        stream_store.upsert_events([ev])
        return True


def iter_connector_records(
    stream_store: StreamStore,
    *,
    connector: str | None = None,
    item_type: str | None = None,
    since: float | None = None,
    until: float | None = None,
    include_archived: bool = True,
    modalities: Iterable[str] = ("im", "email", "doc"),
    limit: int | None = None,
    order: Literal["asc", "desc"] = "asc",
) -> list[dict[str, Any]]:
    """Read individual connector records directly from StreamStore (single source of truth)."""
    conn_filter = str(connector).strip().lower() if connector and connector != "all" else None
    type_filter = str(item_type).strip().lower() if item_type else None
    q_start = float(since) if since is not None else 0.0
    q_end = float(until) if until is not None else 4_102_444_800.0
    egress = ALL_EGRESS_POLICIES if include_archived else CLOUD_EGRESS_ALLOWED
    mods = tuple(modalities)
    if conn_filter == "email":
        mods = tuple(m for m in mods if m == "email")
    elif conn_filter == "feishu":
        mods = tuple(m for m in mods if m in ("im", "doc"))
    if not mods:
        return []

    out: list[dict[str, Any]] = []
    cursor: str | None = None
    fetched_events = 0
    while limit is None or fetched_events < limit:
        page_limit = 500 if limit is None else min(500, limit - fetched_events)
        if page_limit <= 0:
            break
        res = stream_store.query_window(
            start_at=q_start, end_at=q_end, modalities=mods,
            egress_allowed=egress, limit=page_limit, cursor=cursor, order=order,
        )
        batch = res["events"]
        fetched_events += len(batch)
        for ev in batch:
            for rec in _unpack_event_records(ev):
                if conn_filter and rec["connector"] != conn_filter:
                    continue
                if type_filter and rec["item_type"] != type_filter:
                    continue
                if since is not None and rec["occurred_at"] < since:
                    continue
                if until is not None and rec["occurred_at"] > until:
                    continue
                out.append(rec)
        cursor = res.get("next_cursor")
        if not cursor or len(batch) < page_limit:
            break
    return out


def read_connector_record(stream_store: StreamStore, item_id: str) -> dict[str, Any] | None:
    """Read one connector item by its original item_id directly from StreamStore."""
    clean = str(item_id or "").strip()
    if not clean:
        return None
    for candidate in (f"email:email:{clean}", f"doc:feishu:{clean}", f"doc:email:{clean}", f"email:feishu:{clean}"):
        found = _load_bucket_records(stream_store, (candidate,))
        if found:
            return found[0]
    needle = json.dumps(clean, ensure_ascii=False)
    rows = stream_store.db.execute(
        "SELECT id FROM stream_events WHERE modality='im' AND deleted=0 AND excluded=0 AND instr(facets_json, ?) > 0",
        (needle,),
    ).fetchall()
    for r in rows:
        for rec in _load_bucket_records(stream_store, (str(r["id"]),)):
            if rec["id"] == clean:
                return rec
    return None


def publish_connector_records(stream_store: StreamStore, records: list[dict[str, Any]]) -> list[tuple[str, int, str]]:
    return stream_store.upsert_events(_build_connector_events(records)) if records else []


def iter_connector_stream_messages(
    stream_store: StreamStore,
    *,
    since: float | None = None,
    until: float | None = None,
    modalities: Iterable[str] = ("im", "email"),
    connectors: Iterable[str] | None = None,
    egress_allowed: Sequence[EgressPolicy] = CLOUD_EGRESS_ALLOWED,
    limit: int = 4000,
) -> list[dict[str, Any]]:
    allowed = {str(c).strip().lower() for c in connectors} if connectors else None
    include_archived = "local_only" in egress_allowed
    recs = iter_connector_records(
        stream_store, since=since, until=until, include_archived=include_archived,
        modalities=modalities, limit=limit,
    )
    out: list[dict[str, Any]] = []
    for rec in recs:
        if allowed is not None and rec["connector"] not in allowed:
            continue
        meta = rec["metadata"]
        out.append({
            "connector": rec["connector"],
            "item_type": rec["item_type"],
            "thread_id": rec["thread_id"],
            "title": rec["title"],
            "channel": rec["channel"],
            "chat_type": str(meta.get("chat_type") or "").lower(),
            "sender": rec["sender"],
            "sender_id": str(meta.get("sender_id") or "").strip(),
            "is_self": _is_self_sender(rec["sender"], meta),
            "occurred_at": rec["occurred_at"],
            "content": rec["content"],
        })
    return out


def extract_stream_owner_keys(stream_store: StreamStore, *, egress_allowed: Sequence[EgressPolicy] = CLOUD_EGRESS_ALLOWED) -> set[str]:
    keys: set[str] = set()
    res = stream_store.query_window(0.0, 4_102_444_800.0, modalities=("im", "email", "doc"), egress_allowed=egress_allowed, limit=120, order="desc")
    for ev in res["events"]:
        for actor in ev.actors:
            name = str(actor.get("name") or "").strip() if isinstance(actor, dict) else ""
            if name.startswith(("我（", "我(")):
                keys.add(name.lower())
                if (m := re.search(r"[（(]([^）)]+)[）)]", name)) and m.group(1).strip():
                    keys.add(m.group(1).strip().lower())
    return keys


def clear_connector_events(stream_store: StreamStore, connector: str) -> int:
    clean = str(connector or "").strip().lower()
    return stream_store.soft_delete_by_origin_prefix(f"momoagent://connector/{clean}/") if clean else 0


def reconcile_connector_streams(stream_store: StreamStore, connector: str, live_records: list[dict[str, Any]]) -> int:
    clean = str(connector or "").strip().lower()
    if not clean:
        return 0
    new_events = _build_connector_events(live_records)
    with stream_store.write():
        existing_ids = stream_store.active_ids_by_prefix(f"momoagent://connector/{clean}/", by_origin=True)
        return len(stream_store.replace_events(existing_ids, new_events))

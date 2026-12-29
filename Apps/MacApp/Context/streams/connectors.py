"""External connectors (Feishu IM/Docs & Email) modality ingestor for StreamStore."""
from __future__ import annotations

from collections import defaultdict
import datetime as _dt
import json
import re
from typing import Any, Iterable, Sequence

from stream_store import CLOUD_EGRESS_ALLOWED, EgressPolicy, StreamEventWrite, StreamStore

IM_BUCKET_SECONDS = 900  # Group IM messages per thread into 15-minute semantic segments.
IM_ROUTING_FLAGS = frozenset({"search", "situational", "dream", "pulse"})
DOC_EMAIL_ROUTING_FLAGS = frozenset({"search", "dream", "pulse"})
_IM_LINE_RE = re.compile(r"^\[(\d{2}:\d{2})\s+([^\]]+)\]\s*(.*)$")


def _parse_metadata(raw: Any) -> dict[str, Any]:
    if isinstance(raw, dict):
        return raw
    if isinstance(raw, str) and raw.strip():
        try:
            obj = json.loads(raw)
            if isinstance(obj, dict):
                return obj
        except Exception:
            pass
    return {}


def _is_filtered(connector: str, item_type: str, sender: str, meta: dict[str, Any]) -> bool:
    if str(meta.get("policy_action") or "").lower() in ("drop", "archive_only"):
        return True
    if connector == "feishu" and item_type in ("feishu_message", "message", "im", "chat"):
        sid = str(meta.get("sender_id") or sender or "").strip().lower()
        return sid.startswith("cli_") or str(meta.get("msg_type") or "").lower() in ("interactive", "system")
    return False


def _is_self_sender(sender: str, meta: dict[str, Any]) -> bool:
    return bool(meta.get("is_self") or meta.get("from_self") or meta.get("sender_is_owner")) or sender.startswith(("我（", "我("))


def _build_feishu_im_events(records: list[dict[str, Any]]) -> list[StreamEventWrite]:
    buckets: dict[tuple[str, int], list[dict[str, Any]]] = defaultdict(list)
    for rec in records:
        meta = _parse_metadata(rec.get("metadata"))
        if _is_filtered("feishu", str(rec.get("item_type") or "").strip().lower(), str(rec.get("sender") or "").strip(), meta):
            continue
        tid = str(rec.get("thread_id") or rec.get("channel") or rec.get("id") or "default")
        occ = float(rec.get("occurred_at") or 0.0)
        buckets[(tid, int(occ // IM_BUCKET_SECONDS))].append(rec)

    events: list[StreamEventWrite] = []
    for (tid, bucket), msgs in buckets.items():
        msgs.sort(key=lambda m: (float(m.get("occurred_at") or 0.0), str(m.get("id") or "")))
        start_at = float(msgs[0].get("occurred_at") or 0.0)
        end_at = max(start_at, float(msgs[-1].get("occurred_at") or start_at))
        channel_name = str(msgs[-1].get("channel") or msgs[0].get("channel") or tid).strip()
        raw_title = str(msgs[-1].get("title") or msgs[0].get("title") or "").strip()

        lines, entries, actors_map = [], [], {}
        all_self, addressed, owner_replied, unresolved = True, False, False, False
        chat_mode = chat_type = ""

        for m in msgs:
            meta = _parse_metadata(m.get("metadata"))
            sender = str(m.get("sender") or "").strip() or "未知"
            is_self = _is_self_sender(sender, meta)
            all_self &= is_self
            owner_replied |= is_self
            addressed |= bool(meta.get("mentioned_owner") or meta.get("addressed_to_owner") or meta.get("is_p2p"))
            unresolved |= bool(meta.get("unresolved"))
            chat_mode = chat_mode or str(meta.get("chat_mode") or "")
            chat_type = chat_type or str(meta.get("chat_type") or "").lower()

            role = "owner" if is_self else "contact"
            actors_map.setdefault(f"{role}:{sender}", {"name": sender, "role": role})
            body = str(m.get("content") or "").strip()
            occ = float(m.get("occurred_at") or start_at)
            if body:
                hm = _dt.datetime.fromtimestamp(occ).astimezone().strftime("%H:%M")
                lines.append(f"[{hm} {sender}] {body}")
            entries.append({"ts": occ, "sender": sender, "sender_id": str(meta.get("sender_id") or "").strip(), "is_self": is_self, "content": body[:400]})

        if not lines:
            continue
        if not chat_mode:
            non_self = sum(1 for k in actors_map if k.startswith("contact:"))
            chat_mode = "p2p" if non_self <= 1 else ("small_group" if non_self <= 8 else "large_group")

        first_id = str(msgs[0].get("id") or f"b{bucket}")
        events.append(StreamEventWrite(
            id=f"im:feishu:{tid}:{bucket}", modality="im", channel="feishu_im",
            start_at=start_at, end_at=end_at, boundary_complete=True,
            title=f"飞书 · {channel_name}" if channel_name else "飞书消息",
            text="\n".join(lines), actors=tuple(actors_map.values()),
            tags=tuple(p for p in ("feishu", chat_mode) if p),
            facets={
                "connector": "feishu", "item_type": "message", "thread_id": tid, "title": raw_title,
                "channel_name": channel_name, "chat_type": chat_type, "chat_mode": chat_mode,
                "message_count": len(msgs), "item_ids": [str(m.get("id") or "") for m in msgs[:60]],
                "messages": entries[:200], "addressed_to_owner": addressed,
                "owner_replied": owner_replied, "unresolved": unresolved,
            },
            origin_ref=f"momoagent://connector/feishu/{tid}/{first_id}",
            trust_level="self_authored" if all_self else "observed_ambient",
            egress_policy="cloud_ok", routing_flags=IM_ROUTING_FLAGS,
        ))
    return events


def _build_connector_events(records: list[dict[str, Any]]) -> list[StreamEventWrite]:
    feishu_msgs, other_events = [], []
    for rec in records:
        connector = str(rec.get("connector") or "").strip().lower()
        item_type = str(rec.get("item_type") or "").strip().lower()
        item_id = str(rec.get("id") or "").strip()
        if not connector or not item_id:
            continue
        if connector == "feishu" and item_type in ("feishu_message", "message", "im", "chat"):
            feishu_msgs.append(rec)
            continue
        occ = float(rec.get("occurred_at") or rec.get("updated_at") or 0.0)
        if occ <= 0:
            continue
        meta = _parse_metadata(rec.get("metadata"))
        sender = str(rec.get("sender") or "").strip()
        if _is_filtered(connector, item_type, sender, meta):
            continue
        title = str(rec.get("title") or "").strip()
        channel_name = str(rec.get("channel") or "").strip()
        content = str(rec.get("content") or "").strip()
        is_self = _is_self_sender(sender, meta)
        is_email = connector == "email" or item_type == "email"

        text = (
            ((f"主题: {title}\n发件人: {sender}\n" if (title or sender) else "") + content).strip()
            if is_email
            else (f"{title}\n\n{content}".strip() if (title and not content.startswith(title)) else (content or title))
        )
        if not text:
            continue
        facets = {
            "connector": connector, "item_type": item_type or ("email" if is_email else "doc"),
            "item_id": item_id, "thread_id": str(rec.get("thread_id") or "").strip(),
            "title": title, "channel_name": channel_name,
            "sender": sender, "sender_id": str(meta.get("sender_id") or "").strip(),
            "is_self": is_self, "content_preview": content[:400],
            **({"chat_type": str(meta.get("chat_type") or "").lower(), "addressed_to_owner": bool(meta.get("addressed_to_owner", True)), "from_addr": sender}
               if is_email else {"url": str(meta.get("url") or "")}),
        }
        other_events.append(StreamEventWrite(
            id=f"{'email' if is_email else 'doc'}:{connector}:{item_id}",
            modality="email" if is_email else "doc",  # type: ignore[arg-type]
            channel="email" if is_email else f"{connector}_doc",
            start_at=occ, end_at=occ, boundary_complete=True,
            title=title or channel_name or item_id, text=text,
            actors=({"name": sender, "role": "owner" if is_self else "contact"},) if sender else (),
            tags=(connector, item_type or ("email" if is_email else "doc")),
            facets=facets,
            origin_ref=f"momoagent://connector/{'email' if is_email else f'{connector}/doc'}/{item_id}",
            trust_level="self_authored" if is_self else "observed_ambient",
            egress_policy="cloud_ok", routing_flags=DOC_EMAIL_ROUTING_FLAGS,
        ))
    return [*_build_feishu_im_events(feishu_msgs), *other_events]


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
    allowed_connectors = {str(c).strip().lower() for c in connectors} if connectors else None
    q_start = float(since) if since is not None else 0.0
    q_end = float(until) if until is not None else 4_102_444_800.0
    events, cursor, remaining = [], None, max(1, int(limit))
    while remaining > 0:
        page_limit = min(500, remaining)
        res = stream_store.query_window(
            start_at=q_start, end_at=q_end, modalities=tuple(modalities),
            egress_allowed=egress_allowed, limit=page_limit, cursor=cursor, order="asc",
        )
        batch = res["events"]
        events.extend(batch)
        remaining -= len(batch)
        cursor = res.get("next_cursor")
        if not cursor or len(batch) < page_limit:
            break

    out: list[dict[str, Any]] = []
    for ev in events:
        facets = ev.facets if isinstance(ev.facets, dict) else {}
        connector = str(facets.get("connector") or ("email" if ev.modality == "email" else "feishu")).lower()
        if allowed_connectors is not None and connector not in allowed_connectors:
            continue
        base = {
            "connector": connector,
            "item_type": str(facets.get("item_type") or ("message" if ev.modality == "im" else ev.modality)).lower(),
            "thread_id": str(facets.get("thread_id") or ""),
            "title": str(facets.get("title") or ev.title or ""),
            "channel": str(facets.get("channel_name") or ""),
            "chat_type": str(facets.get("chat_type") or "").lower(),
        }
        if ev.modality == "im":
            raw_msgs = facets.get("messages")
            if isinstance(raw_msgs, list) and raw_msgs:
                for entry in raw_msgs:
                    if not isinstance(entry, dict):
                        continue
                    occ = float(entry.get("ts") or ev.start_at)
                    if (since is not None and occ < since) or (until is not None and occ > until):
                        continue
                    out.append({
                        **base, "sender": str(entry.get("sender") or "").strip(),
                        "sender_id": str(entry.get("sender_id") or "").strip(),
                        "is_self": bool(entry.get("is_self")), "occurred_at": occ,
                        "content": str(entry.get("content") or ""),
                    })
            else:
                owner_names = {str(a.get("name") or "") for a in ev.actors if isinstance(a, dict) and a.get("role") == "owner"}
                occ = float(ev.start_at)
                if not ((since is not None and occ < since) or (until is not None and occ > until)):
                    for line in (ev.text or "").splitlines():
                        if m := _IM_LINE_RE.match(line.strip()):
                            sender = m.group(2).strip()
                            out.append({
                                **base, "sender": sender, "sender_id": "",
                                "is_self": sender in owner_names or sender.startswith(("我（", "我(")),
                                "occurred_at": occ, "content": m.group(3).strip(),
                            })
        else:
            occ = float(ev.start_at)
            if (since is not None and occ < since) or (until is not None and occ > until):
                continue
            sender = str(facets.get("sender") or facets.get("from_addr") or "").strip()
            if not sender and ev.actors and isinstance(ev.actors[0], dict):
                sender = str(ev.actors[0].get("name") or "").strip()
            out.append({
                **base, "sender": sender, "sender_id": str(facets.get("sender_id") or "").strip(),
                "is_self": bool(facets.get("is_self")) or sender.startswith(("我（", "我(")),
                "occurred_at": occ, "content": str(facets.get("content_preview") or ev.text or ""),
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
    existing_ids = stream_store.active_ids_by_prefix(f"momoagent://connector/{clean}/", by_origin=True)
    return len(stream_store.replace_events(existing_ids, _build_connector_events(live_records)))

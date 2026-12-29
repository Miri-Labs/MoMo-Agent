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


def _is_filtered_connector_record(connector: str, item_type: str, sender: str, meta: dict[str, Any]) -> bool:
    if str(meta.get("policy_action") or "").lower() in ("drop", "archive_only"):
        return True
    if connector == "feishu" and item_type in ("feishu_message", "message", "im", "chat"):
        sid = str(meta.get("sender_id") or sender or "").strip().lower()
        if sid.startswith("cli_") or str(meta.get("msg_type") or "").lower() in ("interactive", "system"):
            return True
    return False


def _fmt_hm(ts: float) -> str:
    return _dt.datetime.fromtimestamp(float(ts)).astimezone().strftime("%H:%M")


def _build_feishu_im_events(records: list[dict[str, Any]]) -> list[StreamEventWrite]:
    buckets: dict[tuple[str, int], list[dict[str, Any]]] = defaultdict(list)
    for rec in records:
        meta = _parse_metadata(rec.get("metadata"))
        sender = str(rec.get("sender") or "").strip()
        item_type = str(rec.get("item_type") or "").strip().lower()
        if _is_filtered_connector_record("feishu", item_type, sender, meta):
            continue
        tid = str(rec.get("thread_id") or rec.get("channel") or rec.get("id") or "default")
        occ = float(rec.get("occurred_at") or 0.0)
        bucket = int(occ // IM_BUCKET_SECONDS)
        buckets[(tid, bucket)].append(rec)

    events: list[StreamEventWrite] = []
    for (tid, bucket), msgs in buckets.items():
        msgs.sort(key=lambda m: (float(m.get("occurred_at") or 0.0), str(m.get("id") or "")))
        start_at = float(msgs[0].get("occurred_at") or 0.0)
        end_at = max(start_at, float(msgs[-1].get("occurred_at") or start_at))
        channel_name = str(msgs[-1].get("channel") or msgs[0].get("channel") or tid).strip()
        raw_title = str(msgs[-1].get("title") or msgs[0].get("title") or "").strip()

        lines: list[str] = []
        actors_map: dict[str, dict[str, Any]] = {}
        entries: list[dict[str, Any]] = []
        all_self = True
        addressed_to_owner = False
        owner_replied = False
        unresolved = False
        chat_mode = ""
        chat_type = ""

        for m in msgs:
            meta = _parse_metadata(m.get("metadata"))
            sender = str(m.get("sender") or "").strip() or "未知"
            sid = str(meta.get("sender_id") or "").strip()
            is_self = (
                bool(meta.get("is_self") or meta.get("from_self") or meta.get("sender_is_owner"))
                or sender.startswith(("我（", "我("))
            )
            if not is_self:
                all_self = False
            else:
                owner_replied = True
            if meta.get("mentioned_owner") or meta.get("addressed_to_owner") or meta.get("is_p2p"):
                addressed_to_owner = True
            if meta.get("unresolved"):
                unresolved = True
            if meta.get("chat_mode") and not chat_mode:
                chat_mode = str(meta["chat_mode"])
            if meta.get("chat_type") and not chat_type:
                chat_type = str(meta["chat_type"]).lower()

            role = "owner" if is_self else "contact"
            a_key = f"{role}:{sender}"
            if a_key not in actors_map:
                actors_map[a_key] = {"name": sender, "role": role}

            body = str(m.get("content") or "").strip()
            occ = float(m.get("occurred_at") or start_at)
            if body:
                lines.append(f"[{_fmt_hm(occ)} {sender}] {body}")
            entries.append(
                {
                    "ts": occ,
                    "sender": sender,
                    "sender_id": sid,
                    "is_self": is_self,
                    "content": body[:400],
                }
            )

        if not lines:
            continue

        if not chat_mode:
            non_self = {k for k in actors_map if k.startswith("contact:")}
            chat_mode = "p2p" if len(non_self) <= 1 else ("small_group" if len(non_self) <= 8 else "large_group")

        first_id = str(msgs[0].get("id") or f"b{bucket}")
        event_id = f"im:feishu:{tid}:{bucket}"
        origin_ref = f"momoagent://connector/feishu/{tid}/{first_id}"
        events.append(
            StreamEventWrite(
                id=event_id,
                modality="im",
                channel="feishu_im",
                start_at=start_at,
                end_at=end_at,
                boundary_complete=True,
                title=f"飞书 · {channel_name}" if channel_name else "飞书消息",
                text="\n".join(lines),
                actors=tuple(actors_map.values()),
                tags=tuple(p for p in ("feishu", chat_mode) if p),
                facets={
                    "connector": "feishu",
                    "item_type": "message",
                    "thread_id": tid,
                    "title": raw_title,
                    "channel_name": channel_name,
                    "chat_type": chat_type,
                    "chat_mode": chat_mode,
                    "message_count": len(msgs),
                    "item_ids": [str(m.get("id") or "") for m in msgs[:60]],
                    "messages": entries[:200],
                    "addressed_to_owner": addressed_to_owner,
                    "owner_replied": owner_replied,
                    "unresolved": unresolved,
                },
                origin_ref=origin_ref,
                trust_level="self_authored" if all_self else "observed_ambient",
                egress_policy="cloud_ok",
                routing_flags=IM_ROUTING_FLAGS,
            )
        )
    return events


def _build_connector_events(records: list[dict[str, Any]]) -> list[StreamEventWrite]:
    feishu_msgs: list[dict[str, Any]] = []
    other_events: list[StreamEventWrite] = []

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
        title = str(rec.get("title") or "").strip()
        sender = str(rec.get("sender") or "").strip()
        if _is_filtered_connector_record(connector, item_type, sender, meta):
            continue
        channel_name = str(rec.get("channel") or "").strip()
        content = str(rec.get("content") or "").strip()
        thread_id = str(rec.get("thread_id") or "").strip()
        sid = str(meta.get("sender_id") or "").strip()
        chat_type = str(meta.get("chat_type") or "").lower()
        is_self = (
            bool(meta.get("is_self") or meta.get("from_self") or meta.get("sender_is_owner"))
            or sender.startswith(("我（", "我("))
        )

        if connector == "email" or item_type == "email":
            modality = "email"
            event_id = f"email:{connector}:{item_id}"
            origin_ref = f"momoagent://connector/email/{item_id}"
            channel = "email"
            header = f"主题: {title}\n发件人: {sender}\n" if (title or sender) else ""
            text = (header + content).strip()
            actors = ({"name": sender or "未知", "role": "owner" if is_self else "contact"},) if sender else ()
            facets = {
                "connector": connector,
                "item_type": item_type or "email",
                "item_id": item_id,
                "thread_id": thread_id,
                "title": title,
                "channel_name": channel_name,
                "chat_type": chat_type,
                "sender": sender,
                "sender_id": sid,
                "is_self": is_self,
                "content_preview": content[:400],
                "addressed_to_owner": bool(meta.get("addressed_to_owner", True)),
                "from_addr": sender,
            }
            trust = "self_authored" if is_self else "observed_ambient"
        else:
            modality = "doc"
            event_id = f"doc:{connector}:{item_id}"
            origin_ref = f"momoagent://connector/{connector}/doc/{item_id}"
            channel = f"{connector}_doc"
            text = f"{title}\n\n{content}".strip() if (title and not content.startswith(title)) else (content or title)
            actors = ({"name": sender, "role": "owner" if is_self else "contact"},) if sender else ()
            facets = {
                "connector": connector,
                "item_type": item_type or "doc",
                "item_id": item_id,
                "thread_id": thread_id,
                "title": title,
                "channel_name": channel_name,
                "sender": sender,
                "sender_id": sid,
                "is_self": is_self,
                "content_preview": content[:400],
                "url": str(meta.get("url") or ""),
            }
            trust = "self_authored" if is_self else "observed_ambient"

        if not text:
            continue

        other_events.append(
            StreamEventWrite(
                id=event_id,
                modality=modality,  # type: ignore[arg-type]
                channel=channel,
                start_at=occ,
                end_at=occ,
                boundary_complete=True,
                title=title or channel_name or item_id,
                text=text,
                actors=actors,
                tags=(connector, item_type or modality),
                facets=facets,
                origin_ref=origin_ref,
                trust_level=trust,  # type: ignore[arg-type]
                egress_policy="cloud_ok",
                routing_flags=DOC_EMAIL_ROUTING_FLAGS,
            )
        )

    return [*_build_feishu_im_events(feishu_msgs), *other_events]


def publish_connector_records(
    stream_store: StreamStore,
    records: list[dict[str, Any]],
) -> list[tuple[str, int, str]]:
    """Publish normalized Feishu IM/Doc and Email records into StreamStore."""
    if not records:
        return []
    return stream_store.upsert_events(_build_connector_events(records))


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
    """Expand normalized IM/Email/Doc StreamEvents into per-message dicts for analytics consumers."""
    allowed_connectors = {str(c).strip().lower() for c in connectors} if connectors else None
    events = []
    cursor: str | None = None
    remaining = max(1, int(limit))
    q_start = float(since) if since is not None else 0.0
    q_end = float(until) if until is not None else 4_102_444_800.0
    while remaining > 0:
        page_limit = min(500, remaining)
        res = stream_store.query_window(
            start_at=q_start,
            end_at=q_end,
            modalities=tuple(modalities),
            egress_allowed=egress_allowed,
            limit=page_limit,
            cursor=cursor,
            order="asc",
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
        item_type = str(facets.get("item_type") or ("message" if ev.modality == "im" else ev.modality)).lower()
        thread_id = str(facets.get("thread_id") or "")
        channel_name = str(facets.get("channel_name") or "")
        title = str(facets.get("title") or ev.title or "")
        chat_type = str(facets.get("chat_type") or "").lower()

        if ev.modality == "im":
            raw_msgs = facets.get("messages")
            if isinstance(raw_msgs, list) and raw_msgs:
                for entry in raw_msgs:
                    if not isinstance(entry, dict):
                        continue
                    occ = float(entry.get("ts") or ev.start_at)
                    if since is not None and occ < since:
                        continue
                    if until is not None and occ > until:
                        continue
                    out.append(
                        {
                            "connector": connector,
                            "item_type": item_type,
                            "thread_id": thread_id,
                            "title": title,
                            "channel": channel_name,
                            "chat_type": chat_type,
                            "sender": str(entry.get("sender") or "").strip(),
                            "sender_id": str(entry.get("sender_id") or "").strip(),
                            "is_self": bool(entry.get("is_self")),
                            "occurred_at": occ,
                            "content": str(entry.get("content") or ""),
                        }
                    )
            else:
                owner_names = {str(a.get("name") or "") for a in ev.actors if isinstance(a, dict) and a.get("role") == "owner"}
                for line in (ev.text or "").splitlines():
                    m = _IM_LINE_RE.match(line.strip())
                    if not m:
                        continue
                    sender = m.group(2).strip()
                    body = m.group(3).strip()
                    occ = float(ev.start_at)
                    if (since is not None and occ < since) or (until is not None and occ > until):
                        continue
                    out.append(
                        {
                            "connector": connector,
                            "item_type": item_type,
                            "thread_id": thread_id,
                            "title": title,
                            "channel": channel_name,
                            "chat_type": chat_type,
                            "sender": sender,
                            "sender_id": "",
                            "is_self": sender in owner_names or sender.startswith(("我（", "我(")),
                            "occurred_at": occ,
                            "content": body,
                        }
                    )
        else:
            occ = float(ev.start_at)
            if (since is not None and occ < since) or (until is not None and occ > until):
                continue
            sender = str(facets.get("sender") or facets.get("from_addr") or "").strip()
            if not sender and ev.actors:
                first_actor = ev.actors[0]
                if isinstance(first_actor, dict):
                    sender = str(first_actor.get("name") or "").strip()
            out.append(
                {
                    "connector": connector,
                    "item_type": item_type,
                    "thread_id": thread_id,
                    "title": title,
                    "channel": channel_name,
                    "chat_type": chat_type,
                    "sender": sender,
                    "sender_id": str(facets.get("sender_id") or "").strip(),
                    "is_self": bool(facets.get("is_self")) or sender.startswith(("我（", "我(")),
                    "occurred_at": occ,
                    "content": str(facets.get("content_preview") or ev.text or ""),
                }
            )
    return out


def extract_stream_owner_keys(
    stream_store: StreamStore,
    *,
    egress_allowed: Sequence[EgressPolicy] = CLOUD_EGRESS_ALLOWED,
) -> set[str]:
    """Extract normalized owner display keys from IM/Doc/Email stream actors (e.g. '我（姓名）')."""
    keys: set[str] = set()
    res = stream_store.query_window(
        start_at=0.0,
        end_at=4_102_444_800.0,
        modalities=("im", "email", "doc"),
        egress_allowed=egress_allowed,
        limit=120,
        order="desc",
    )
    for ev in res["events"]:
        for actor in ev.actors:
            if not isinstance(actor, dict):
                continue
            name = str(actor.get("name") or "").strip()
            if not name:
                continue
            if name.startswith(("我（", "我(")):
                keys.add(name.lower())
                m = re.search(r"[（(]([^）)]+)[）)]", name)
                if m and m.group(1).strip():
                    keys.add(m.group(1).strip().lower())
    return keys


def clear_connector_events(
    stream_store: StreamStore,
    connector: str,
) -> int:
    """Soft-delete all active stream events for a disconnected connector (allows clean reconnect later)."""
    clean = str(connector or "").strip().lower()
    if not clean:
        return 0
    return stream_store.soft_delete_by_origin_prefix(f"momoagent://connector/{clean}/")


def reconcile_connector_streams(
    stream_store: StreamStore,
    connector: str,
    live_records: list[dict[str, Any]],
) -> int:
    """Reconcile a connector's live records in StreamStore, soft-deleting dropped/muted/bot items."""
    clean = str(connector or "").strip().lower()
    if not clean:
        return 0
    prefix = f"momoagent://connector/{clean}/"
    escaped = prefix.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
    existing_ids = [
        str(r["id"])
        for r in stream_store.db.execute(
            "SELECT id FROM stream_events WHERE deleted=0 AND excluded=0 AND origin_ref LIKE ? ESCAPE '\\'",
            (escaped + "%",),
        ).fetchall()
    ]
    events = _build_connector_events(live_records)
    committed = stream_store.replace_events(existing_ids, events)
    return len(committed)

"""Chat modality ingestor: mirrors eligible conversation messages into StreamStore."""
from __future__ import annotations

from contextlib import closing
import json
from pathlib import Path
import sqlite3
from typing import Any

from stream_store import StreamEventWrite, StreamStore

CHAT_ROUTING_FLAGS = frozenset({"search", "situational", "dream", "pulse"})


def _build_chat_event(
    *,
    message_id: str,
    seq: int,
    role: str,
    content: str,
    created_at: float,
    attachments: list[dict[str, Any]] | None = None,
) -> StreamEventWrite | None:
    text = str(content or "").strip()
    if not text or role not in ("user", "assistant"):
        return None
    is_user = role == "user"
    att_names = [
        str(a.get("name") or "")
        for a in (attachments or [])
        if isinstance(a, dict) and a.get("name")
    ]
    return StreamEventWrite(
        id=f"chat:{int(seq)}",
        modality="chat",
        channel="momo_chat",
        start_at=float(created_at),
        end_at=float(created_at),
        boundary_complete=True,
        title="用户消息" if is_user else "MoMo 回复",
        text=text,
        actors=({"name": "我", "role": "owner"},) if is_user else ({"name": "MoMo", "role": "assistant"},),
        tags=("chat", role),
        facets={
            "message_id": str(message_id),
            "seq": int(seq),
            "role": role,
            "basis": "user_statement" if is_user else "assistant_statement",
            "attachments": att_names,
        },
        origin_ref=f"momoagent://chat/{message_id}",
        trust_level="user_explicit" if is_user else "observed_ambient",
        egress_policy="cloud_ok",
        routing_flags=CHAT_ROUTING_FLAGS if is_user else frozenset({"search"}),
    )


def _row_to_chat_event(row: sqlite3.Row) -> StreamEventWrite | None:
    seq = int(row["seq"])
    keys = row.keys()
    msg_id = str(row["id"]) if "id" in keys and row["id"] else f"seq-{seq}"
    attachments = None
    if "attachments_json" in keys and row["attachments_json"]:
        try:
            raw_att = json.loads(row["attachments_json"])
            if isinstance(raw_att, list):
                attachments = raw_att
        except Exception:
            pass
    return _build_chat_event(
        message_id=msg_id,
        seq=seq,
        role=str(row["role"] or ""),
        content=str(row["content"] or ""),
        created_at=float(row["created_at"]),
        attachments=attachments,
    )


def publish_chat_message(
    stream_store: StreamStore,
    *,
    message_id: str,
    seq: int,
    role: str,
    content: str,
    created_at: float,
    attachments: list[dict[str, Any]] | None = None,
) -> list[tuple[str, int, str]]:
    ev = _build_chat_event(
        message_id=message_id,
        seq=seq,
        role=role,
        content=content,
        created_at=created_at,
        attachments=attachments,
    )
    return stream_store.upsert_events([ev]) if ev is not None else []


def sync_chat_messages(
    stream_store: StreamStore,
    conversation_db_path: str | Path,
    *,
    since_seq: int = 0,
    limit: int = 500,
) -> tuple[int, int]:
    """Incrementally sync eligible chat messages from conversation.sqlite into StreamStore.

    Returns `(max_synced_seq, committed_count)`.
    """
    path = Path(conversation_db_path)
    if not path.is_file():
        return since_seq, 0
    from memory_review import eligible_chat_messages

    with closing(sqlite3.connect(f"{path.as_uri()}?mode=ro", uri=True, timeout=2)) as chat:
        chat.row_factory = sqlite3.Row
        base_sql = eligible_chat_messages(chat)
        rows = chat.execute(
            f"SELECT * FROM ({base_sql}) WHERE seq > ? ORDER BY seq ASC LIMIT ?",
            (int(since_seq), int(limit)),
        ).fetchall()
    if not rows:
        return since_seq, 0

    events: list[StreamEventWrite] = []
    max_seq = since_seq
    for row in rows:
        max_seq = max(max_seq, int(row["seq"]))
        ev = _row_to_chat_event(row)
        if ev is not None:
            events.append(ev)
    committed = stream_store.upsert_events(events)
    return max_seq, len(committed)


def reconcile_chat_messages(
    stream_store: StreamStore,
    conversation_db_path: str | Path,
) -> int:
    """Reconcile inserts, edits, and deletions from conversation.sqlite into StreamStore."""
    path = Path(conversation_db_path)
    if not path.is_file():
        return 0
    from memory_review import eligible_chat_messages

    with closing(sqlite3.connect(f"{path.as_uri()}?mode=ro", uri=True, timeout=2)) as chat:
        chat.row_factory = sqlite3.Row
        rows = chat.execute(eligible_chat_messages(chat)).fetchall()

    events: list[StreamEventWrite] = []
    live_ids: set[str] = set()
    for row in rows:
        ev = _row_to_chat_event(row)
        if ev is not None:
            live_ids.add(ev.id)
            events.append(ev)
    existing_ids = stream_store.active_ids_by_prefix("chat:", modality="chat")
    stale_ids = [eid for eid in existing_ids if eid not in live_ids]
    committed = stream_store.replace_events(stale_ids, events)
    return len(committed)


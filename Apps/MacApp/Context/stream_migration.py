"""One-shot idempotent backfill from legacy context.sqlite & conversation.sqlite into streams.sqlite."""
from __future__ import annotations

import json
from pathlib import Path
import sqlite3
from typing import Any

from stream_store import StreamStore, canonical_json, resolve_data_dir
from streams.audio import publish_audio_source
from streams.chat import sync_chat_messages
from streams.connectors import publish_connector_records
from streams.health import publish_health_snapshot
from streams.phone import publish_phone_snapshot

MIGRATION_KEYS = ("audio", "connectors", "phone", "health", "chat", "cursors_aligned")


def _load_status(stream_store: StreamStore) -> dict[str, int]:
    raw = stream_store.get_meta("migration_status")
    if raw:
        try:
            obj = json.loads(raw)
            if isinstance(obj, dict):
                return {str(k): int(v) for k, v in obj.items()}
        except Exception:
            pass
    return {}


def _save_status(stream_store: StreamStore, status: dict[str, int]) -> None:
    stream_store.set_meta("migration_status", canonical_json(status))


def _table_exists(db: sqlite3.Connection, name: str) -> bool:
    return (
        db.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (name,)
        ).fetchone()
        is not None
    )


def migrate_legacy_stores_to_streams(
    data_or_context_dir: str | Path,
    *,
    context_store=None,
    stream_store: StreamStore | None = None,
    force: bool = False,
) -> dict[str, Any]:
    """Idempotently backfill legacy modality tables into `streams.sqlite` and align consumer watermarks.

    Safe to re-run after partial crash or interruption; never mutates legacy `context.sqlite`.
    """
    owns_stream = stream_store is None
    ss = stream_store if stream_store is not None else StreamStore(data_or_context_dir)
    data_dir = resolve_data_dir(data_or_context_dir)
    ctx_dir = Path(data_or_context_dir)
    if ctx_dir.name != "context" and not (ctx_dir / "context.sqlite").is_file():
        ctx_dir = data_dir / "context"
    context_db_path = ctx_dir / "context.sqlite"
    conv_db_path = data_dir / "runtime" / "conversation.sqlite"

    stats: dict[str, Any] = {
        "skipped": False,
        "audio_sources": 0,
        "connector_items": 0,
        "phone_snapshots": 0,
        "health_snapshots": 0,
        "chat_messages": 0,
        "aligned_seq": 0,
    }
    try:
        status = {} if force else _load_status(ss)
        if not force and all(status.get(k) == 1 for k in MIGRATION_KEYS):
            stats["skipped"] = True
            return stats

        owns_ctx = False
        cs = context_store
        if cs is None and context_db_path.is_file():
            from context_store import ContextStore
            cs = ContextStore(ctx_dir)
            owns_ctx = True

        try:
            if cs is not None:
                # 1. Audio sources + memory_exclusions
                if status.get("audio") != 1 and _table_exists(cs.db, "sources"):
                    src_rows = cs.db.execute(
                        "SELECT id FROM sources WHERE deleted=0 ORDER BY updated ASC"
                    ).fetchall()
                    for r in src_rows:
                        publish_audio_source(cs, ss, str(r["id"]))
                        stats["audio_sources"] += 1
                    status["audio"] = 1
                    _save_status(ss, status)

                # 2. Connector items (Feishu & Email)
                if status.get("connectors") != 1:
                    if _table_exists(cs.db, "connector_items"):
                        c_rows = [
                            dict(r)
                            for r in cs.db.execute(
                                "SELECT id, connector, item_type, thread_id, title, sender, channel, "
                                "content, occurred_at, updated_at, metadata FROM connector_items "
                                "ORDER BY occurred_at ASC"
                            ).fetchall()
                        ]
                        publish_connector_records(ss, c_rows)
                        stats["connector_items"] = len(c_rows)
                    status["connectors"] = 1
                    _save_status(ss, status)

                # 3. Phone source snapshots
                if status.get("phone") != 1:
                    if _table_exists(cs.db, "phone_source_snapshots"):
                        p_rows = cs.db.execute(
                            "SELECT device_id, kind, revision, payload, synced_at "
                            "FROM phone_source_snapshots ORDER BY device_id, kind"
                        ).fetchall()
                        for r in p_rows:
                            try:
                                doc = json.loads(r["payload"])
                            except Exception:
                                continue
                            if isinstance(doc, dict):
                                doc.setdefault("device_id", str(r["device_id"]))
                                doc.setdefault("kind", str(r["kind"]))
                                doc.setdefault("revision", int(r["revision"] or 1))
                                publish_phone_snapshot(
                                    ss,
                                    doc,
                                    synced_at=float(r["synced_at"]) if r["synced_at"] is not None else None,
                                )
                                stats["phone_snapshots"] += 1
                    status["phone"] = 1
                    _save_status(ss, status)

                # 4. Health snapshots
                if status.get("health") != 1:
                    if _table_exists(cs.db, "health_snapshots"):
                        h_rows = cs.db.execute(
                            "SELECT device_id, revision, payload, synced_at "
                            "FROM health_snapshots ORDER BY device_id"
                        ).fetchall()
                        for r in h_rows:
                            try:
                                doc = json.loads(r["payload"])
                            except Exception:
                                continue
                            if isinstance(doc, dict):
                                doc.setdefault("device_id", str(r["device_id"]))
                                doc.setdefault("revision", int(r["revision"] or 1))
                                for k in ("observations", "sleep_sessions", "workouts", "activity_summaries"):
                                    doc.setdefault(k, [])
                                publish_health_snapshot(
                                    ss,
                                    doc,
                                    synced_at=float(r["synced_at"]) if r["synced_at"] is not None else None,
                                )
                                stats["health_snapshots"] += 1
                    status["health"] = 1
                    _save_status(ss, status)
            else:
                for key in ("audio", "connectors", "phone", "health"):
                    status[key] = 1
                _save_status(ss, status)

            # 5. Chat messages from conversation.sqlite
            if status.get("chat") != 1:
                if conv_db_path.is_file():
                    cursor_seq = 0
                    total_chat = 0
                    while True:
                        nxt, count = sync_chat_messages(ss, conv_db_path, since_seq=cursor_seq, limit=500)
                        total_chat += count
                        if nxt <= cursor_seq:
                            break
                        cursor_seq = nxt
                    stats["chat_messages"] = total_chat
                status["chat"] = 1
                _save_status(ss, status)

            # 6. Align proactive cursors to current max_ingest_seq so historical records
            #    are never replayed as fresh proactive notifications after upgrade.
            if status.get("cursors_aligned") != 1:
                watermark = ss.max_ingest_seq()
                for consumer in ("realtime_triage", "life_pulse", "dream"):
                    cur_seq, _ = ss.get_cursor(consumer)
                    if cur_seq == 0 and watermark > 0:
                        ss.set_cursor_exact(consumer, watermark, state={"migrated": True})
                # Keep memory_search at 0 so FTS5 rebuilds cleanly over all backfilled streams.
                stats["aligned_seq"] = watermark
                status["cursors_aligned"] = 1
                _save_status(ss, status)
        finally:
            if owns_ctx and cs is not None:
                cs.close()
        return stats
    finally:
        if owns_stream:
            ss.close()

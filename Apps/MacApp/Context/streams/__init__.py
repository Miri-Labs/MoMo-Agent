"""Modality-specific ingestors publishing normalized StreamEvents into StreamStore."""
from __future__ import annotations

from typing import Any, Literal, Sequence

from stream_store import CLOUD_EGRESS_ALLOWED, EgressPolicy, Modality, StreamEvent, StreamStore
from streams.audio import publish_audio_source, tombstone_audio_source
from streams.chat import publish_chat_message, sync_chat_messages
from streams.connectors import clear_connector_events, publish_connector_records, reconcile_connector_streams
from streams.health import publish_health_snapshot
from streams.phone import publish_phone_snapshot
from streams.screen import (
    ScreenStreamIngestor,
    load_screen_config,
    prune_screen_keyframes,
    redact_screen_secrets,
    save_screen_config,
)


def read_active_snapshot_stream(
    ss: StreamStore,
    meta_key: str,
    modality: Modality,
    start_at: float,
    end_at: float,
    *,
    active_states: tuple[str, ...] = ("enabled",),
    egress_allowed: Sequence[EgressPolicy] = CLOUD_EGRESS_ALLOWED,
    limit: int = 500,
    order: Literal["asc", "desc"] = "asc",
    latest_only: bool = False,
) -> tuple[dict[str, dict[str, Any]], list[StreamEvent], str]:
    """Load active device metadata for a snapshot-backed modality and query its events."""
    meta_map = ss.load_meta_dict(meta_key)
    ordered = sorted(meta_map.items(), key=lambda kv: float(kv[1].get("observed_at") or 0.0), reverse=True)
    active_items = [(dev_id, doc) for dev_id, doc in ordered if doc.get("state") in active_states]
    if not active_items:
        state = str(ordered[0][1].get("state") or "not_synced") if ordered else "not_synced"
        return {}, [], state
    selected = active_items[:1] if latest_only else active_items
    active_devs = dict(selected)
    state = str(selected[0][1].get("state") or "enabled")
    win = ss.query_window(
        start_at, end_at, modalities=[modality], egress_allowed=egress_allowed, limit=limit, order=order,
    )
    events = [ev for ev in win["events"] if ev.device_id in active_devs]
    return active_devs, events, state


__all__ = [
    "ScreenStreamIngestor",
    "clear_connector_events",
    "load_screen_config",
    "prune_screen_keyframes",
    "publish_audio_source",
    "publish_chat_message",
    "publish_connector_records",
    "publish_health_snapshot",
    "publish_phone_snapshot",
    "read_active_snapshot_stream",
    "reconcile_connector_streams",
    "redact_screen_secrets",
    "save_screen_config",
    "sync_chat_messages",
    "tombstone_audio_source",
]

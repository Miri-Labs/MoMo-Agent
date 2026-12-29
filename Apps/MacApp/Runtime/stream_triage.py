"""Multi-stream realtime triage (`stream_triage.py`): generalizes recording triage with modality & change-kind guards."""
from __future__ import annotations

from stream_store import CLOUD_EGRESS_ALLOWED, StreamEvent, StreamStore
import recording_triage as _base

# Re-export proven coalescing constants & helpers for callers.
DEFER_FLUSH_CHARS = _base.DEFER_FLUSH_CHARS
DEFER_MAX_AGE_SECONDS = _base.DEFER_MAX_AGE_SECONDS
DEFER_SILENCE_FLUSH_SECONDS = _base.DEFER_SILENCE_FLUSH_SECONDS
READ_HISTORY = _base.READ_HISTORY
REFERENCE_MARKER = _base.REFERENCE_MARKER
TRANSCRIPT_CARD_CHARS = _base.TRANSCRIPT_CARD_CHARS
TRANSCRIPT_SESSION_GAP_SECONDS = _base.TRANSCRIPT_SESSION_GAP_SECONDS
merge_transcript_cards = _base.merge_transcript_cards
split_transcript_card = _base.split_transcript_card
transcript_session_start = _base.transcript_session_start

REALTIME_ALLOWED_CHANGE_KINDS: frozenset[str] = frozenset({"created", "content_updated"})


def is_eligible_for_realtime_triage(event: StreamEvent) -> bool:
    """Only non-screen streams explicitly declaring `realtime` on substantive content changes enter realtime triage."""
    if event.deleted or event.excluded:
        return False
    if event.modality == "screen":
        return False
    if "realtime" not in event.routing_flags:
        return False
    if event.egress_policy not in CLOUD_EGRESS_ALLOWED:
        return False
    if event.change_kind not in REALTIME_ALLOWED_CHANGE_KINDS:
        return False
    return bool(event.text.strip())


def pull_realtime_stream_events(
    stream_store: StreamStore,
    *,
    consumer: str = "realtime_triage",
    limit: int = 50,
) -> tuple[list[StreamEvent], int]:
    """Pull eligible realtime stream events since `consumer` cursor (filtering out metadata_updated & tombstones)."""
    batch = stream_store.pull_since(
        consumer,
        routing_flag="realtime",
        egress_allowed=CLOUD_EGRESS_ALLOWED,
        change_kinds=("created", "content_updated"),
        include_tombstones=False,
        limit=limit,
    )
    eligible = [ev for ev in batch["events"] if is_eligible_for_realtime_triage(ev)]
    return eligible, int(batch["next_ingest_seq"])


class StreamTriage(_base.RecordingTriage):
    """Unified realtime stream triage queue; rejects screen modality and non-substantive metadata updates."""

    def enqueue(self, event: dict, *, first_span_id: str = "") -> None:
        modality = str(event.get("modality") or "audio").strip().lower()
        change_kind = str(event.get("change_kind") or "created").strip().lower()
        if modality == "screen":
            return
        if change_kind not in REALTIME_ALLOWED_CHANGE_KINDS:
            return
        super().enqueue(event, first_span_id=first_span_id)

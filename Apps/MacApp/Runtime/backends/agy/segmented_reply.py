"""Muse-style streaming multi-bubble segmented reply PoC for the AGY chat backend.

Implements:
1. Soft prompt protocol (`SEGMENTED_REPLY_PROMPT_HINT`) so `agy` separates natural
   conversational beats with blank lines while keeping short replies single-bubble
   and heavy/structured content intact.
2. Streaming state-machine chunker (`StreamingBubbleChunker`) that emits Bubble 1
   as soon as the first safe paragraph boundary arrives from `agent_message_chunk`,
   protects fenced code blocks / lists / tables / headings / `momo-choices` cards,
   merges tiny orphan fragments, and caps bubble count.
3. Human-like log-curve + jitter typing delay (`compute_bubble_delay`) and
   interruptible barge-in pacing (`SegmentedBubblePacer`).
4. LLM context history stitching (`stitch_assistant_turns`) so consecutive
   assistant bubbles from the same `run_id` replay cleanly as one turn.
"""
from __future__ import annotations

from collections.abc import Callable, Iterable, Mapping
from dataclasses import dataclass
import math
import os
import random
import re
from typing import Any

SEGMENTED_REPLY_ENV = "MOMO_AGY_SEGMENTED_REPLY"

SEGMENTED_REPLY_PROMPT_HINT = (
    "## 自然分段多气泡回复风格（Muse 节奏）\n"
    "- 像真人在聊天窗口里发消息一样：如果是简短回应（寒暄、一句确认、单个短句），直接发 **1 条气泡**，不要强行拆句。\n"
    "- 如果你的回答天然包含 **2–3 个小意群**（例如「先接话/回应情绪 → 给出核心结论或建议 → 轻巧补一句追问或提醒」），用**一个空行**把每个意群隔开，系统会自动按真人节奏逐条发出独立气泡（控制在 2–4 条以内，每条精炼顺口）。\n"
    "- 遇到**代码块、Markdown 列表/表格/多级标题、长篇技术拆解或 `momo-choices` 选择卡片**时，保持结构完整，不要把列表或代码拆散成碎气泡。"
)

_EXPLICIT_SPLIT_RE = re.compile(r"\s*(?:<\|bubble\|>|</?bubble>)\s*", re.IGNORECASE)
_FENCE_RE = re.compile(r"(?m)^\s*(?:```|~~~)")
_CHOICE_CARD_RE = re.compile(r"```momo-choices\b", re.IGNORECASE)
_HEADING_RE = re.compile(r"(?m)^\s*#{1,6}\s+\S")
_LIST_RE = re.compile(r"(?m)^\s*(?:[-*+]\s+\S|\d+\.\s+\S)")
_TABLE_RE = re.compile(r"(?m)^\s*\|.+\|")
_BLOCKQUOTE_RE = re.compile(r"(?m)^\s*>\s+\S")
_ATTACHMENT_RE = re.compile(r"(?m)(?:^|\n)\s*(?:附件：\[|\[附件)")
_PARAGRAPH_SPLIT_RE = re.compile(r"\n[ \t]*\n+")


@dataclass(frozen=True)
class SegmentedReplyConfig:
    enabled: bool = True
    max_bubbles: int = 4
    min_first_chars: int = 3
    min_bubble_chars: int = 8
    max_total_chars: int = 600
    min_delay_s: float = 0.55
    max_delay_s: float = 1.65
    jitter_s: float = 0.24
    delay_scale: float = 1.0
    poll_interval_s: float = 0.04


def segmented_reply_enabled_from_env(env: Mapping[str, str] | None = None) -> bool:
    source = os.environ if env is None else env
    raw = str(source.get(SEGMENTED_REPLY_ENV, "")).strip().lower()
    return raw in {"1", "true", "yes", "on"}


def normalize_segment_text(text: str) -> str:
    normalized = str(text or "").replace("\r\n", "\n").replace("\r", "\n")
    normalized = _EXPLICIT_SPLIT_RE.sub("\n\n", normalized)
    return normalized


def has_unclosed_fence(text: str) -> bool:
    return len(_FENCE_RE.findall(text)) % 2 == 1


def is_structured_block(text: str) -> bool:
    """Return True if text contains Markdown structures that must not be split into chat bubbles."""
    if not text:
        return False
    return bool(
        _FENCE_RE.search(text)
        or _CHOICE_CARD_RE.search(text)
        or _HEADING_RE.search(text)
        or _LIST_RE.search(text)
        or _TABLE_RE.search(text)
        or _BLOCKQUOTE_RE.search(text)
        or _ATTACHMENT_RE.search(text)
    )


def should_bypass_segmentation(text: str, config: SegmentedReplyConfig | None = None) -> bool:
    cfg = config or SegmentedReplyConfig()
    cleaned = normalize_segment_text(text).strip()
    if not cleaned:
        return True
    if len(cleaned) > cfg.max_total_chars:
        return True
    if is_structured_block(cleaned):
        return True
    return False


def split_into_bubbles(
    text: str,
    config: SegmentedReplyConfig | None = None,
    *,
    max_bubbles_override: int | None = None,
    allow_leading_bypass: bool = True,
) -> list[str]:
    """Split a completed reply into 1..max_bubbles natural conversational bubbles."""
    cfg = config or SegmentedReplyConfig()
    cleaned = normalize_segment_text(text).strip()
    if not cleaned:
        return []
    limit = max(1, int(max_bubbles_override if max_bubbles_override is not None else cfg.max_bubbles))
    if limit == 1 or (allow_leading_bypass and should_bypass_segmentation(cleaned, cfg)):
        return [cleaned]

    # Split safely outside fenced code blocks.
    raw_parts = _split_outside_fences(cleaned)
    if len(raw_parts) <= 1:
        return [cleaned]

    # If any paragraph is a heavy structured block (code/list/table/heading/choice),
    # keep the entire tail intact when it starts structured, or attach trailing card cleanly.
    merged: list[str] = []
    for part in raw_parts:
        piece = part.strip()
        if not piece:
            continue
        if not merged:
            merged.append(piece)
            continue
        # Merge tiny trailing/middle fragments into neighbor so we never emit awkward 2-char bubbles.
        if len(piece) < cfg.min_bubble_chars and not _CHOICE_CARD_RE.search(piece):
            merged[-1] = f"{merged[-1]}\n\n{piece}"
        elif len(merged) == 1 and len(merged[0]) < cfg.min_first_chars:
            merged[0] = f"{merged[0]}\n\n{piece}"
        else:
            merged.append(piece)

    if len(merged) > limit:
        head = merged[: limit - 1]
        tail = "\n\n".join(merged[limit - 1 :])
        merged = [*head, tail]

    return [item.strip() for item in merged if item.strip()]


def _split_outside_fences(text: str) -> list[str]:
    """Split text on blank lines while keeping fenced blocks (` ``` ` / `~~~`) completely intact."""
    lines = text.split("\n")
    blocks: list[str] = []
    buf: list[str] = []
    in_fence = False
    fence_char = ""
    fence_len = 0

    for line in lines:
        stripped = line.lstrip()
        fence_match = re.match(r"^(`{3,}|~{3,})", stripped)
        if fence_match:
            marker = fence_match.group(1)
            if not in_fence:
                in_fence = True
                fence_char = marker[0]
                fence_len = len(marker)
            elif marker[0] == fence_char and len(marker) >= fence_len and stripped[len(marker):].strip() == "":
                in_fence = False
            buf.append(line)
            continue

        if not in_fence and stripped == "":
            if buf:
                candidate = "\n".join(buf).strip()
                if candidate:
                    blocks.append(candidate)
                buf = []
            continue
        buf.append(line)

    if buf:
        candidate = "\n".join(buf).strip()
        if candidate:
            blocks.append(candidate)
    return blocks


def compute_bubble_delay(
    next_bubble_text: str,
    bubble_index: int,
    config: SegmentedReplyConfig | None = None,
    *,
    rng: random.Random | None = None,
) -> float:
    """Compute human-like typing pause before emitting `bubble_index` (0-indexed).

    Bubble 0 always has 0.0s added delay to keep first-bubble latency minimal.
    Subsequent bubbles use a bounded logarithmic curve over character count plus jitter.
    """
    cfg = config or SegmentedReplyConfig()
    if bubble_index <= 0 or cfg.delay_scale <= 0.0:
        return 0.0
    char_count = len(str(next_bubble_text or "").strip())
    base = 0.35 + 0.34 * math.log(char_count + 1)
    clamped = min(cfg.max_delay_s, max(cfg.min_delay_s, base))
    jitter_gen = rng if rng is not None else random
    half_jitter = max(0.0, cfg.jitter_s) / 2.0
    jitter = jitter_gen.uniform(-half_jitter, half_jitter) if half_jitter > 0 else 0.0
    return max(0.0, (clamped + jitter) * cfg.delay_scale)


class StreamingBubbleChunker:
    """Incrementally extracts safe conversational bubbles from streaming ACP text chunks."""

    def __init__(self, config: SegmentedReplyConfig | None = None) -> None:
        self.config = config or SegmentedReplyConfig()
        self._buffer: str = ""
        self._total_seen_chars: int = 0
        self._emitted_count: int = 0
        self._bypass: bool = not self.config.enabled
        self._suppressed: bool = False
        self._finished: bool = False

    @property
    def emitted_count(self) -> int:
        return self._emitted_count

    @property
    def bypassed(self) -> bool:
        return self._bypass

    def suppress(self) -> None:
        """Stop streaming emission (e.g. when router invokes a worker dispatch tool)."""
        self._suppressed = True

    def feed(self, chunk: str) -> list[str]:
        """Consume one streaming text piece and return any newly completed safe bubbles."""
        if self._finished or not chunk:
            return []
        self._buffer += chunk
        self._total_seen_chars += len(chunk)

        if self._suppressed or self._bypass:
            return []

        normalized = normalize_segment_text(self._buffer)
        # Before emitting Bubble 1, if heavy/structured content or length limit triggers, bypass cleanly.
        if self._emitted_count == 0 and (
            self._total_seen_chars > self.config.max_total_chars or is_structured_block(normalized)
        ):
            self._bypass = True
            return []

        # Never split if we already hit max_bubbles - 1 (last slot accumulates remainder cleanly).
        if self._emitted_count >= max(1, self.config.max_bubbles) - 1:
            return []

        ready: list[str] = []
        working = normalized
        while self._emitted_count < max(1, self.config.max_bubbles) - 1:
            match = _PARAGRAPH_SPLIT_RE.search(working)
            if match is None:
                break
            head = working[: match.start()].strip()
            tail = working[match.end() :]
            if not head:
                working = tail
                continue
            # Never split mid-fence or on a structured block.
            if has_unclosed_fence(head) or is_structured_block(head):
                if self._emitted_count == 0:
                    self._bypass = True
                break
            min_len = self.config.min_first_chars if self._emitted_count == 0 else self.config.min_bubble_chars
            if len(head) < min_len:
                # Hold tiny fragment so it merges with the next paragraph rather than emitting an orphan.
                break
            ready.append(head)
            self._emitted_count += 1
            working = tail

        self._buffer = working
        return ready

    def finish(self) -> list[str]:
        """Flush remaining buffered text into final bubble(s) at turn completion."""
        if self._finished:
            return []
        self._finished = True
        if self._suppressed:
            self._buffer = ""
            return []

        remainder = normalize_segment_text(self._buffer).strip()
        self._buffer = ""
        if not remainder:
            return []

        if self._bypass:
            self._emitted_count += 1
            return [remainder]

        remaining_slots = max(1, self.config.max_bubbles - self._emitted_count)
        # If nothing was emitted during streaming (e.g. single-chunk reply), run full bypass-aware split.
        bubbles = split_into_bubbles(
            remainder,
            self.config,
            max_bubbles_override=remaining_slots,
            allow_leading_bypass=(self._emitted_count == 0),
        )
        self._emitted_count += len(bubbles)
        return bubbles


def stitch_assistant_turns(
    rows: Iterable[Mapping[str, Any]],
    *,
    exclude_run_id: str = "",
) -> list[dict[str, str]]:
    """Collapse consecutive assistant bubbles sharing a `run_id` into one logical LLM history turn.

    UI stores one row per emitted bubble (for Muse spine grouping & barge-in accuracy),
    while LLM context replay should see one coherent assistant turn per `run_id`.
    """
    stitched: list[dict[str, str]] = []
    for row in rows:
        role = str(row.get("role") or "").strip()
        if role not in ("user", "assistant"):
            continue
        run_id = str(row.get("run_id") or "").strip()
        if exclude_run_id and run_id == exclude_run_id and role == "user":
            continue
        content = str(row.get("content") or "").strip()
        if not content:
            continue
        if (
            role == "assistant"
            and run_id
            and stitched
            and stitched[-1]["role"] == "assistant"
            and stitched[-1]["run_id"] == run_id
        ):
            stitched[-1]["content"] = f"{stitched[-1]['content']}\n\n{content}"
        else:
            stitched.append({"role": role, "run_id": run_id, "content": content})
    return stitched


async def interruptible_sleep(
    seconds: float,
    *,
    should_abort: Callable[[], bool],
    poll_interval_s: float = 0.04,
) -> bool:
    """Sleep up to `seconds`, returning `True` immediately if `should_abort()` becomes True."""
    import asyncio
    import time

    if seconds <= 0.0:
        return should_abort()
    deadline = time.monotonic() + seconds
    step = max(0.01, float(poll_interval_s))
    while True:
        if should_abort():
            return True
        remaining = deadline - time.monotonic()
        if remaining <= 0.0:
            return should_abort()
        await asyncio.sleep(min(step, remaining))

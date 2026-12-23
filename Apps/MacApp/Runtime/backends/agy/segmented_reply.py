"""Muse-style streaming multi-bubble segmented reply support for the AGY chat backend.

Implements:
1. Bounded, opt-in configuration (`SegmentedReplyConfig`, `load_segmented_reply_config`)
   resolvable from `profile/config.yaml` (`chat.segmented_reply`) and `MOMO_AGY_SEGMENTED_*`
   environment overrides.
2. Soft prompt protocol (`SEGMENTED_REPLY_PROMPT_HINT`) guiding `agy` to separate natural
   conversational beats with blank lines while keeping short replies single-bubble and
   heavy/structured content intact.
3. Streaming state-machine chunker (`StreamingBubbleChunker`) with lookahead that emits
   Bubble 1 as soon as the next paragraph is confirmed to be conversational prose, while
   strictly protecting fenced code blocks, Markdown lists/tables/headings/blockquotes/math,
   `momo-choices` cards, links/URLs, attachment references, lead-in colons, and short
   greetings from accidental splitting.
4. Human-like bounded log-curve + jitter typing delay (`compute_bubble_delay`) and
   interruptible barge-in sleep (`interruptible_sleep`).
5. LLM context history stitching (`stitch_assistant_turns`) so consecutive assistant
   bubbles sharing a `run_id` replay cleanly as a single coherent turn.
"""
from __future__ import annotations

from collections.abc import Callable, Iterable, Mapping
from dataclasses import dataclass
import math
import os
from pathlib import Path
import random
import re
from typing import Any

SEGMENTED_REPLY_ENV = "MOMO_AGY_SEGMENTED_REPLY"
SEGMENTED_REPLY_WAIT_REASON = "segmented_reply"

SEGMENTED_REPLY_PROMPT_HINT = (
    "## 自然分段多气泡回复风格（Muse 节奏）\n"
    "- 像真人在聊天窗口里发消息一样：如果是简短回应（寒暄、一句确认、单个短句），直接发 **1 条气泡**，不要强行拆句。\n"
    "- 如果你的回答天然包含 **2–3 个小意群**（例如「先接话/回应情绪 → 给出核心结论或建议 → 轻巧补一句追问或提醒」），"
    "用**一个空行**把每个意群隔开，系统会自动按真人节奏逐条发出独立气泡（控制在 2–4 条以内，每条精炼顺口）。\n"
    "- 遇到**代码块、Markdown 列表/表格/多级标题、链接或原音引用、附件交付、长篇技术拆解或 `momo-choices` 选择卡片**时，"
    "保持整段结构完整，不要把列表、代码、链接或卡片拆散成碎气泡。"
)

_TRUE_STRINGS = frozenset({"1", "true", "yes", "on"})
_FALSE_STRINGS = frozenset({"0", "false", "no", "off"})

_EXPLICIT_SPLIT_RE = re.compile(r"\s*(?:<\|bubble\|>|</?bubble>)\s*", re.IGNORECASE)
_FENCE_RE = re.compile(r"(?m)^\s*(?:`{3,}|~{3,})")
_CHOICE_CARD_RE = re.compile(r"```[ \t]*momo-choices\b", re.IGNORECASE)
_HEADING_RE = re.compile(r"(?m)^\s*#{1,6}\s+\S")
_LIST_RE = re.compile(
    r"(?m)^\s*(?:[-*+]\s+\S|\d+[.)]\s+\S|\d+、\s*\S|[（(]\d+[)）]\s*\S|[①②③④⑤⑥⑦⑧⑨⑩]\s*\S)"
)
_TABLE_RE = re.compile(r"(?m)^\s*\|.+\|")
_BLOCKQUOTE_RE = re.compile(r"(?m)^\s*>\s+\S")
_DISPLAY_MATH_RE = re.compile(r"(?m)^\s*\$\$")
_ATTACHMENT_RE = re.compile(
    r"(?m)^\s*(?:(?:[-*+]|\d+[.)])\s+)?(?:附件\s*[：:]|\[附件|Attachment\s*:)",
    re.IGNORECASE,
)
_LINK_RE = re.compile(
    r"(?:\[[^\[\]\r\n]+\]\([^()\r\n]+\)|\[[^\[\]\r\n]+\]\[[^\[\]\r\n]*\]|"
    r"^\s*\[[^\[\]\r\n]+\]:\s+\S|(?:https?|momoagent|file)://\S+)",
    re.IGNORECASE | re.MULTILINE,
)
_LEAD_IN_COLON_RE = re.compile(r"[：:]\s*[\*`_\"'”’）)\]]*$")
_STRUCTURED_TAIL_PREFIX_RE = re.compile(
    r"^(?:`{1,3}|~{1,3}|#{1,6}(?:\s|$)|[-*+](?:\s|$)|\d+[.)、]|[（(]\d+[)）]|[①②③④⑤⑥⑦⑧⑨⑩]|"
    r"\||>(?:\s|$)|\${1,2}|附件|附$|\[|https?://|momoagent://|file://|Attachment\s*:)",
    re.IGNORECASE,
)
_PARAGRAPH_SPLIT_RE = re.compile(r"\n[ \t]*\n+")


def _parse_bool(raw: Any) -> bool | None:
    if isinstance(raw, bool):
        return raw
    if isinstance(raw, (int, float)):
        return bool(raw)
    if isinstance(raw, str):
        val = raw.strip().lower()
        if val in _TRUE_STRINGS:
            return True
        if val in _FALSE_STRINGS:
            return False
    return None


def _parse_int(raw: Any, default: int) -> int:
    if raw is None or isinstance(raw, bool):
        return default
    try:
        return int(str(raw).strip())
    except (TypeError, ValueError):
        return default


def _parse_float(raw: Any, default: float) -> float:
    if raw is None or isinstance(raw, bool):
        return default
    try:
        val = float(str(raw).strip())
        return val if math.isfinite(val) else default
    except (TypeError, ValueError):
        return default


@dataclass(frozen=True)
class SegmentedReplyConfig:
    enabled: bool = True
    max_bubbles: int = 4
    min_first_chars: int = 3
    min_bubble_chars: int = 10
    min_total_chars_for_split: int = 24
    max_total_chars: int = 600
    min_delay_s: float = 0.70
    max_delay_s: float = 1.55
    jitter_s: float = 0.22
    delay_scale: float = 1.0
    poll_interval_s: float = 0.04
    lookahead_chars: int = 8

    def __post_init__(self) -> None:
        max_bubbles = max(1, min(6, _parse_int(self.max_bubbles, 4)))
        min_first = max(1, min(100, _parse_int(self.min_first_chars, 3)))
        min_bubble = max(1, min(200, _parse_int(self.min_bubble_chars, 10)))
        min_total_split = max(0, min(500, _parse_int(self.min_total_chars_for_split, 24)))
        max_total = max(80, min(4000, _parse_int(self.max_total_chars, 600)))
        min_delay = max(0.0, min(5.0, _parse_float(self.min_delay_s, 0.70)))
        max_delay = max(min_delay, min(5.0, _parse_float(self.max_delay_s, 1.55)))
        jitter = max(0.0, min(1.0, _parse_float(self.jitter_s, 0.22)))
        delay_scale = max(0.0, min(3.0, _parse_float(self.delay_scale, 1.0)))
        poll_interval = max(0.01, min(0.25, _parse_float(self.poll_interval_s, 0.04)))
        lookahead = max(0, min(64, _parse_int(self.lookahead_chars, 8)))

        object.__setattr__(self, "enabled", bool(self.enabled))
        object.__setattr__(self, "max_bubbles", max_bubbles)
        object.__setattr__(self, "min_first_chars", min_first)
        object.__setattr__(self, "min_bubble_chars", min_bubble)
        object.__setattr__(self, "min_total_chars_for_split", min_total_split)
        object.__setattr__(self, "max_total_chars", max_total)
        object.__setattr__(self, "min_delay_s", min_delay)
        object.__setattr__(self, "max_delay_s", max_delay)
        object.__setattr__(self, "jitter_s", jitter)
        object.__setattr__(self, "delay_scale", delay_scale)
        object.__setattr__(self, "poll_interval_s", poll_interval)
        object.__setattr__(self, "lookahead_chars", lookahead)

    @classmethod
    def from_mapping(
        cls,
        raw: Mapping[str, Any] | bool | None,
        *,
        base: SegmentedReplyConfig | None = None,
    ) -> SegmentedReplyConfig:
        ref = base or cls(enabled=False)
        if raw is None:
            return ref
        if isinstance(raw, bool):
            return cls(
                enabled=raw,
                max_bubbles=ref.max_bubbles,
                min_first_chars=ref.min_first_chars,
                min_bubble_chars=ref.min_bubble_chars,
                min_total_chars_for_split=ref.min_total_chars_for_split,
                max_total_chars=ref.max_total_chars,
                min_delay_s=ref.min_delay_s,
                max_delay_s=ref.max_delay_s,
                jitter_s=ref.jitter_s,
                delay_scale=ref.delay_scale,
                poll_interval_s=ref.poll_interval_s,
                lookahead_chars=ref.lookahead_chars,
            )
        if not isinstance(raw, Mapping):
            return ref
        parsed_enabled = _parse_bool(raw.get("enabled"))
        return cls(
            enabled=ref.enabled if parsed_enabled is None else parsed_enabled,
            max_bubbles=_parse_int(raw.get("max_bubbles"), ref.max_bubbles),
            min_first_chars=_parse_int(raw.get("min_first_chars"), ref.min_first_chars),
            min_bubble_chars=_parse_int(raw.get("min_bubble_chars"), ref.min_bubble_chars),
            min_total_chars_for_split=_parse_int(
                raw.get("min_total_chars_for_split"), ref.min_total_chars_for_split
            ),
            max_total_chars=_parse_int(raw.get("max_total_chars"), ref.max_total_chars),
            min_delay_s=_parse_float(raw.get("min_delay_s"), ref.min_delay_s),
            max_delay_s=_parse_float(raw.get("max_delay_s"), ref.max_delay_s),
            jitter_s=_parse_float(raw.get("jitter_s"), ref.jitter_s),
            delay_scale=_parse_float(raw.get("delay_scale"), ref.delay_scale),
            poll_interval_s=_parse_float(raw.get("poll_interval_s"), ref.poll_interval_s),
            lookahead_chars=_parse_int(raw.get("lookahead_chars"), ref.lookahead_chars),
        )

    @classmethod
    def from_env(
        cls,
        env: Mapping[str, str] | None = None,
        *,
        base: SegmentedReplyConfig | None = None,
    ) -> SegmentedReplyConfig:
        source = os.environ if env is None else env
        ref = base or cls(enabled=False)
        parsed_enabled = _parse_bool(source.get(SEGMENTED_REPLY_ENV))
        return cls(
            enabled=ref.enabled if parsed_enabled is None else parsed_enabled,
            max_bubbles=_parse_int(source.get("MOMO_AGY_SEGMENTED_MAX_BUBBLES"), ref.max_bubbles),
            min_first_chars=_parse_int(source.get("MOMO_AGY_SEGMENTED_MIN_FIRST_CHARS"), ref.min_first_chars),
            min_bubble_chars=_parse_int(source.get("MOMO_AGY_SEGMENTED_MIN_BUBBLE_CHARS"), ref.min_bubble_chars),
            min_total_chars_for_split=_parse_int(
                source.get("MOMO_AGY_SEGMENTED_MIN_TOTAL_SPLIT_CHARS"), ref.min_total_chars_for_split
            ),
            max_total_chars=_parse_int(source.get("MOMO_AGY_SEGMENTED_MAX_TOTAL_CHARS"), ref.max_total_chars),
            min_delay_s=_parse_float(source.get("MOMO_AGY_SEGMENTED_MIN_DELAY_S"), ref.min_delay_s),
            max_delay_s=_parse_float(source.get("MOMO_AGY_SEGMENTED_MAX_DELAY_S"), ref.max_delay_s),
            jitter_s=_parse_float(source.get("MOMO_AGY_SEGMENTED_JITTER_S"), ref.jitter_s),
            delay_scale=_parse_float(source.get("MOMO_AGY_SEGMENTED_DELAY_SCALE"), ref.delay_scale),
            poll_interval_s=_parse_float(source.get("MOMO_AGY_SEGMENTED_POLL_INTERVAL_S"), ref.poll_interval_s),
            lookahead_chars=_parse_int(source.get("MOMO_AGY_SEGMENTED_LOOKAHEAD_CHARS"), ref.lookahead_chars),
        )


def segmented_reply_enabled_from_env(env: Mapping[str, str] | None = None) -> bool:
    source = os.environ if env is None else env
    parsed = _parse_bool(source.get(SEGMENTED_REPLY_ENV))
    return bool(parsed) if parsed is not None else False


def load_segmented_reply_config(
    data_dir: Path | None = None,
    *,
    base_env: Mapping[str, str] | None = None,
    env: Mapping[str, str] | None = None,
    enabled_override: bool | None = None,
    config_override: SegmentedReplyConfig | None = None,
    default_enabled: bool = False,
) -> SegmentedReplyConfig:
    """Resolve segmented reply config with clear precedence:

    `config_override` > `enabled_override` > `base_env` > `env`/`os.environ` >
    `profile/config.yaml` (`chat.segmented_reply`) > safe defaults (`enabled=False`).
    """
    if config_override is not None:
        if enabled_override is None:
            return config_override
        return SegmentedReplyConfig.from_mapping(bool(enabled_override), base=config_override)

    cfg = SegmentedReplyConfig(enabled=default_enabled)

    if data_dir is not None:
        try:
            from model_setup import load_config

            profile_cfg = load_config(Path(data_dir))
            chat_cfg = profile_cfg.get("chat") if isinstance(profile_cfg, Mapping) else None
            if isinstance(chat_cfg, Mapping) and "segmented_reply" in chat_cfg:
                cfg = SegmentedReplyConfig.from_mapping(chat_cfg.get("segmented_reply"), base=cfg)
        except Exception:
            pass

    cfg = SegmentedReplyConfig.from_env(os.environ if env is None else env, base=cfg)
    if base_env is not None:
        cfg = SegmentedReplyConfig.from_env(base_env, base=cfg)
    if enabled_override is not None:
        cfg = SegmentedReplyConfig.from_mapping(bool(enabled_override), base=cfg)
    return cfg


def normalize_segment_text(text: str) -> str:
    normalized = str(text or "").replace("\r\n", "\n").replace("\r", "\n")
    normalized = _EXPLICIT_SPLIT_RE.sub("\n\n", normalized)
    return normalized


def has_unclosed_fence(text: str) -> bool:
    return len(_FENCE_RE.findall(text)) % 2 == 1


def has_unclosed_inline_code(text: str) -> bool:
    """Return True if non-fenced inline backticks are unbalanced."""
    if not text or "`" not in text:
        return False
    stripped_fences = _FENCE_RE.sub("", text)
    return stripped_fences.count("`") % 2 == 1


def is_lead_in_paragraph(text: str) -> bool:
    """Return True when a paragraph ends with an introductory colon (`:` / `：`)."""
    stripped = str(text or "").strip()
    if not stripped:
        return False
    return bool(_LEAD_IN_COLON_RE.search(stripped))


def is_structured_block(text: str) -> bool:
    """Return True if text contains Markdown/card/link/attachment structures that must stay intact."""
    if not text:
        return False
    return bool(
        _FENCE_RE.search(text)
        or _CHOICE_CARD_RE.search(text)
        or _HEADING_RE.search(text)
        or _LIST_RE.search(text)
        or _TABLE_RE.search(text)
        or _BLOCKQUOTE_RE.search(text)
        or _DISPLAY_MATH_RE.search(text)
        or _ATTACHMENT_RE.search(text)
        or _LINK_RE.search(text)
    )


def _looks_like_structured_start(tail: str) -> bool:
    stripped = tail.lstrip()
    if not stripped:
        return False
    return bool(_STRUCTURED_TAIL_PREFIX_RE.match(stripped))


def should_bypass_segmentation(text: str, config: SegmentedReplyConfig | None = None) -> bool:
    cfg = config or SegmentedReplyConfig()
    if not cfg.enabled or cfg.max_bubbles <= 1:
        return True
    cleaned = normalize_segment_text(text).strip()
    if not cleaned:
        return True
    if len(cleaned) < cfg.min_total_chars_for_split:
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
    if not cfg.enabled or limit == 1:
        return [cleaned]
    # Structured content (code, lists, tables, links, attachments, momo-choices) is ALWAYS protected,
    # even when flushing a streaming remainder after Bubble 1 was already emitted.
    if is_structured_block(cleaned):
        return [cleaned]
    if allow_leading_bypass and should_bypass_segmentation(cleaned, cfg):
        return [cleaned]
    if not allow_leading_bypass and len(cleaned) > cfg.max_total_chars:
        return [cleaned]

    # Split safely outside fenced code blocks.
    raw_parts = _split_outside_fences(cleaned)
    if len(raw_parts) <= 1:
        return [cleaned]

    merged: list[str] = []
    idx = 0
    while idx < len(raw_parts):
        piece = raw_parts[idx].strip()
        idx += 1
        if not piece:
            continue
        # Never leave a lead-in colon paragraph ("如下：" / "原因如下：") dangling as its own bubble.
        while is_lead_in_paragraph(piece) and idx < len(raw_parts):
            nxt = raw_parts[idx].strip()
            idx += 1
            if nxt:
                piece = f"{piece}\n\n{nxt}"
        if not merged:
            merged.append(piece)
            continue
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
            elif marker[0] == fence_char and len(marker) >= fence_len and stripped[len(marker) :].strip() == "":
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
        self._bypass: bool = (not self.config.enabled) or (self.config.max_bubbles <= 1)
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
        # If heavy/structured content or max length triggers at ANY point (before or after Bubble 1),
        # stop further incremental splitting so the remaining content stays intact as one bubble.
        if self._total_seen_chars > self.config.max_total_chars or is_structured_block(normalized):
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
            # Protect fences, structured blocks, unbalanced inline code, and introductory colons.
            if (
                has_unclosed_fence(head)
                or has_unclosed_inline_code(head)
                or is_structured_block(head)
            ):
                self._bypass = True
                break
            if is_lead_in_paragraph(head):
                # Keep lead-in sentence attached to whatever follows.
                break
            tail_stripped = tail.strip()
            if _looks_like_structured_start(tail_stripped):
                # Next paragraph looks like code/list/table/card/link/attachment — hold & wait!
                if is_structured_block(tail_stripped):
                    self._bypass = True
                break
            # Require a short lookahead into the next paragraph so we never prematurely emit
            # an intro sentence right before ```code / ```momo-choices / lists / links arrive.
            if len(tail_stripped) < self.config.lookahead_chars:
                break
            min_len = self.config.min_first_chars if self._emitted_count == 0 else self.config.min_bubble_chars
            if len(head) < min_len:
                # Hold tiny fragment so it merges with the next paragraph rather than emitting an orphan.
                break
            if self._emitted_count == 0 and (len(head) + len(tail_stripped)) < self.config.min_total_chars_for_split:
                # Avoid splitting brief two-line greetings before we know the reply is genuinely multi-beat.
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

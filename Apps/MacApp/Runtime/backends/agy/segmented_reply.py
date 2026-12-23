"""Muse-style streaming multi-bubble segmented reply support for the AGY chat backend.

Implements:
1. Bounded, opt-in configuration (`SegmentedReplyConfig`, `load_segmented_reply_config`)
   resolvable from `profile/config.yaml` (`chat.segmented_reply`) and `MOMO_AGY_SEGMENTED_*`
   environment overrides.
2. Explicit `<message_break/>` + anti-AI-voice prompt contract (`SEGMENTED_REPLY_PROMPT_HINT`)
   shared across foreground Chat Router and background Workers.
3. Dual-track code-aware chunking (`split_into_bubbles`, `StreamingBubbleChunker`,
   `sanitize_message_breaks`):
   - **Explicit mode** (when `<message_break/>` / legacy `<|bubble|>` / `</?bubble>` appears
     outside fenced code blocks and inline code spans): splits strictly on explicit tags while
     preserving intra-bubble newlines, unlocking mixed prose → attachment / HTML live window /
     `momo-choices` card delivery, and still enforcing per-bubble guards (code fences, inline
     code, lead-in colons, bubble cap, zero tag leakage).
   - **Fallback mode** (no explicit tag): retains safe blank-line lookahead splitting while
     globally protecting structured Markdown/code/tables/lists/links/attachments/`momo-choices`
     and short greetings from accidental splitting.
4. Human-like bounded log-curve + jitter typing delay (`compute_bubble_delay`) with
   elapsed-time deduction and wakeable interruptible sleep (`interruptible_sleep`).
5. LLM context history stitching (`stitch_assistant_turns`) so consecutive assistant
   bubbles sharing a `run_id` replay cleanly as a single coherent turn.
"""
from __future__ import annotations

import asyncio
from collections.abc import Callable, Iterable, Mapping
from dataclasses import dataclass
import math
import os
from pathlib import Path
import random
import re
import time
from typing import Any

SEGMENTED_REPLY_ENV = "MOMO_AGY_SEGMENTED_REPLY"
SEGMENTED_REPLY_WAIT_REASON = "segmented_reply"

SEGMENTED_REPLY_PROMPT_HINT = (
    "## 微信活人感与分段节奏\n"
    "- **显式换气 `<message_break/>`**：普通换行只管单个气泡内的段落间距；当你像真人一样想分 2–3 条气泡说"
    "（例如「先接情绪/一句结论 → 展开补充或附件/HTML 活窗 → 轻巧补一句追问或 `momo-choices` 选择卡」），"
    "在换泡处放 `<message_break/>`。正文后附 `momo-choices` 选择卡时，也在卡片前放 `<message_break/>` 让它独立成卡；"
    "单句寒暄或极短答复保持 1 条气泡，不要硬拆。\n"
    "- **结构保护**：禁止把引子句与紧随其后的 Markdown 列表拆开；附件、图片、链接或 `momo-choices` 前的句子"
    "必须以句号完整收尾，严禁留悬空冒号（如“如下：”）。\n"
    "- **精炼只管文字，不压查证**：该深挖的查实做透，发给主人的日常聊天力求一屏看完；避免电报体碎片"
    "（不要“大概率行；看情况，先核对”，要说“大概率没问题，不过动手前我建议先核对一件事”）。\n"
    "- **去 AI 排版 3 禁**：日常聊天正文禁用 `#` 标题、少用长破折号、默认不加粗（提到人名、日期或价格本身"
    "不需要加粗，仅在信息密集回复中对少数扫读锚点短词加粗）；长方案、正式报告或代码说明仍保持工整清晰。"
)

_TRUE_STRINGS = frozenset({"1", "true", "yes", "on"})
_FALSE_STRINGS = frozenset({"0", "false", "no", "off"})

_EXPLICIT_SPLIT_RE = re.compile(r"<message_break\s*/?>|<\|bubble\|>|</?bubble>", re.IGNORECASE)
_EXPLICIT_TAG_CANONICAL_PREFIXES = (
    "<message_break/>",
    "<message_break />",
    "<message_break>",
    "<|bubble|>",
    "<bubble>",
    "</bubble>",
)
_PARTIAL_MESSAGE_BREAK_RE = re.compile(r"^<message_break\s*/?$", re.IGNORECASE)
_FENCE_LINE_RE = re.compile(r"^[ \t]*(`{3,}|~{3,})")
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
    r"(?m)^\s*(?:(?:[-*+]|\d+[.)])\s+)?(?:附件\s*[：:]|\[附件|Attachment\s*:|!\[[^\[\]\r\n]*\]\([^()\r\n]+\))",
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
    r"\||>(?:\s|$)|\${1,2}|附件|附$|\[|!\[|https?://|momoagent://|file://|Attachment\s*:)",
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


def _normalize_newlines(text: str) -> str:
    return str(text or "").replace("\r\n", "\n").replace("\r", "\n")


def _find_matching_inline_code_end(text: str, start_after_ticks: int, tick_len: int, limit: int) -> int:
    """Return index immediately after matching closing backtick run of length `tick_len`, or -1."""
    i = start_after_ticks
    while i < limit:
        if text[i] == "`":
            j = i
            while j < limit and text[j] == "`":
                j += 1
            if (j - i) == tick_len:
                return j
            i = j
            continue
        # Do not cross blank lines (CommonMark paragraph break).
        if text[i] == "\n" and i + 1 < limit and text[i + 1] == "\n":
            return -1
        i += 1
    return -1


def find_explicit_break_spans(text: str, *, streaming: bool = False) -> list[tuple[int, int]]:
    """Return `(start, end)` spans of explicit break tags outside fenced code blocks and inline code.

    When `streaming=True`, an unclosed inline backtick run holds off break matching for the rest
    of the current paragraph (until a blank line or EOF) so tags inside an in-progress inline code
    span never split prematurely or latch explicit mode.
    """
    normalized = _normalize_newlines(text)
    if "<" not in normalized:
        return []
    spans: list[tuple[int, int]] = []
    n = len(normalized)
    in_fence = False
    fence_char = ""
    fence_len = 0
    pos = 0

    while pos < n:
        nl = normalized.find("\n", pos)
        line_end = n if nl == -1 else nl
        line = normalized[pos:line_end]
        scan_start = pos
        fence_match = _FENCE_LINE_RE.match(line)
        if fence_match:
            marker = fence_match.group(1)
            if not in_fence:
                in_fence = True
                fence_char = marker[0]
                fence_len = len(marker)
                pos = line_end + 1
                continue
            rest = line[fence_match.end() :].strip()
            if marker[0] == fence_char and len(marker) >= fence_len:
                if rest == "":
                    in_fence = False
                    pos = line_end + 1
                    continue
                if _EXPLICIT_SPLIT_RE.match(rest):
                    # Closing fence immediately followed on the same line by `<message_break/>`:
                    # close the fence and scan the remainder of the line for explicit breaks.
                    in_fence = False
                    scan_start = pos + fence_match.end()
        if in_fence:
            pos = line_end + 1
            continue

        i = scan_start
        while i < line_end:
            ch = normalized[i]
            if ch == "`":
                j = i
                while j < line_end and normalized[j] == "`":
                    j += 1
                tick_len = j - i
                # Inline code spans may wrap across single newlines within the same paragraph.
                close_end = _find_matching_inline_code_end(normalized, j, tick_len, n)
                if close_end != -1:
                    if close_end > line_end:
                        # Advance outer loop past the line containing the closing ticks.
                        next_nl = normalized.find("\n", close_end)
                        line_end = n if next_nl == -1 else next_nl
                    i = close_end
                    continue
                if streaming:
                    para_break = normalized.find("\n\n", j)
                    if para_break == -1:
                        return spans
                    next_nl = normalized.find("\n", para_break + 2)
                    line_end = n if next_nl == -1 else next_nl
                    i = para_break + 2
                    continue
                i = j
                continue
            if ch == "<":
                m = _EXPLICIT_SPLIT_RE.match(normalized, i)
                if m is not None:
                    spans.append((m.start(), m.end()))
                    i = m.end()
                    continue
            i += 1
        pos = line_end + 1

    return spans


def has_explicit_break(text: str, *, streaming: bool = False) -> bool:
    return bool(find_explicit_break_spans(text, streaming=streaming))


def _is_partial_break_tag(fragment: str) -> bool:
    if not fragment or not fragment.startswith("<") or ">" in fragment:
        return False
    lower = fragment.lower()
    if any(prefix.startswith(lower) for prefix in _EXPLICIT_TAG_CANONICAL_PREFIXES):
        return True
    return bool(_PARTIAL_MESSAGE_BREAK_RE.match(lower))


def _has_trailing_partial_break_tag(text: str) -> bool:
    if not text:
        return False
    last_lt = text.rfind("<")
    if last_lt < 0 or (len(text) - last_lt) > 24:
        return False
    tail = text[last_lt:]
    if ">" in tail:
        return False
    return _is_partial_break_tag(tail)


def sanitize_message_breaks(text: str, *, replacement: str = "\n\n") -> str:
    """Safely remove any explicit `<message_break/>` tags outside code blocks/inline code.

    Preserves tags mentioned inside fenced code blocks or inline code spans, and collapses
    redundant/leading/trailing breaks cleanly so raw protocol tags never leak to UI or storage.
    """
    normalized = _normalize_newlines(text)
    spans = find_explicit_break_spans(normalized)
    if not spans:
        return normalized
    parts: list[str] = []
    cursor = 0
    for start, end in spans:
        chunk = normalized[cursor:start].strip()
        if chunk:
            parts.append(chunk)
        cursor = end
    tail = normalized[cursor:].strip()
    if tail:
        parts.append(tail)
    return replacement.join(parts)


def normalize_segment_text(text: str) -> str:
    """Normalize line endings and safely strip explicit break tags into blank lines."""
    return sanitize_message_breaks(text, replacement="\n\n")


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


def _is_standalone_card_or_attachment(text: str) -> bool:
    stripped = str(text or "").strip()
    if not stripped:
        return False
    return bool(_CHOICE_CARD_RE.search(stripped) or _ATTACHMENT_RE.search(stripped))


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
    if _is_partial_break_tag(stripped.split(None, 1)[0]):
        return True
    return bool(_STRUCTURED_TAIL_PREFIX_RE.match(stripped))


def should_bypass_segmentation(text: str, config: SegmentedReplyConfig | None = None) -> bool:
    cfg = config or SegmentedReplyConfig()
    if not cfg.enabled or cfg.max_bubbles <= 1:
        return True
    normalized = _normalize_newlines(text).strip()
    if not normalized:
        return True
    # Explicit `<message_break/>` protocol unlocks mixed prose + attachment/card bubbles!
    if has_explicit_break(normalized):
        return False
    if len(normalized) < cfg.min_total_chars_for_split:
        return True
    if len(normalized) > cfg.max_total_chars:
        return True
    if is_structured_block(normalized):
        return True
    return False


def _split_explicit_parts(normalized: str, spans: list[tuple[int, int]]) -> list[str]:
    parts: list[str] = []
    cursor = 0
    for start, end in spans:
        chunk = normalized[cursor:start].strip()
        if chunk:
            parts.append(chunk)
        cursor = end
    tail = normalized[cursor:].strip()
    if tail:
        parts.append(tail)
    return parts


def split_into_bubbles(
    text: str,
    config: SegmentedReplyConfig | None = None,
    *,
    max_bubbles_override: int | None = None,
    allow_leading_bypass: bool = True,
) -> list[str]:
    """Split a completed reply into 1..max_bubbles natural conversational bubbles.

    Dual-track protocol:
    - **Explicit mode** (contains `<message_break/>` / `<|bubble|>` / `</?bubble>` outside code):
      splits strictly on explicit delimiters, preserving intra-bubble newlines and permitting
      mixed prose + attachment / HTML live window / `momo-choices` bubbles, while still enforcing
      lead-in colon merging, code-block safety, and `max_bubbles` bounds.
    - **Fallback mode** (no explicit delimiter): applies safe blank-line heuristic splitting with
      global structured-content protection and short-reply anti-over-splitting.
    """
    cfg = config or SegmentedReplyConfig()
    normalized = _normalize_newlines(text).strip()
    if not normalized:
        return []
    limit = max(1, int(max_bubbles_override if max_bubbles_override is not None else cfg.max_bubbles))
    explicit_spans = find_explicit_break_spans(normalized)

    if not cfg.enabled or limit == 1:
        sanitized = sanitize_message_breaks(normalized).strip()
        return [sanitized] if sanitized else []

    if explicit_spans:
        raw_parts = _split_explicit_parts(normalized, explicit_spans)
        if not raw_parts:
            return []
        if len(raw_parts) == 1:
            return raw_parts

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
            # Avoid emitting a 1-2 char stray plain-text fragment as an orphan bubble.
            if not merged:
                while (
                    len(piece) < cfg.min_first_chars
                    and not _is_standalone_card_or_attachment(piece)
                    and idx < len(raw_parts)
                ):
                    nxt = raw_parts[idx].strip()
                    idx += 1
                    if nxt:
                        piece = f"{piece}\n\n{nxt}"
                merged.append(piece)
                continue
            if len(piece) < cfg.min_first_chars and not _is_standalone_card_or_attachment(piece):
                merged[-1] = f"{merged[-1]}\n\n{piece}"
            else:
                merged.append(piece)

        if len(merged) > limit:
            head = merged[: limit - 1]
            tail = "\n\n".join(merged[limit - 1 :])
            merged = [*head, tail]

        return [item.strip() for item in merged if item.strip()]

    # Fallback mode (no explicit break tags): protect structured content & short replies globally.
    if is_structured_block(normalized):
        return [normalized]
    if allow_leading_bypass and should_bypass_segmentation(normalized, cfg):
        return [normalized]
    if not allow_leading_bypass and len(normalized) > cfg.max_total_chars:
        return [normalized]

    raw_parts = _split_outside_fences(normalized)
    if len(raw_parts) <= 1:
        return [normalized]

    merged = []
    idx = 0
    while idx < len(raw_parts):
        piece = raw_parts[idx].strip()
        idx += 1
        if not piece:
            continue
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
    elapsed_s: float = 0.0,
) -> float:
    """Compute human-like typing pause before emitting `bubble_index` (0-indexed).

    Bubble 0 always has 0.0s added delay to keep first-bubble latency minimal.
    Subsequent bubbles use a bounded logarithmic curve over character count plus jitter,
    minus any already-elapsed wall-clock generation time (`elapsed_s`) since the prior bubble.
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
    target = max(0.0, (clamped + jitter) * cfg.delay_scale)
    deducted = max(0.0, float(elapsed_s)) if math.isfinite(float(elapsed_s)) else 0.0
    return max(0.0, target - deducted)


class StreamingBubbleChunker:
    """Dual-track incremental chunker extracting safe bubbles from streaming ACP text chunks."""

    def __init__(self, config: SegmentedReplyConfig | None = None) -> None:
        self.config = config or SegmentedReplyConfig()
        self._buffer: str = ""
        self._total_seen_chars: int = 0
        self._emitted_count: int = 0
        self._hard_disabled: bool = (not self.config.enabled) or (self.config.max_bubbles <= 1)
        self._fallback_bypass: bool = self._hard_disabled
        self._explicit_mode: bool = False
        self._suppressed: bool = False
        self._tool_paused: bool = False
        self._finished: bool = False

    @property
    def emitted_count(self) -> int:
        return self._emitted_count

    @property
    def bypassed(self) -> bool:
        return self._hard_disabled or (self._fallback_bypass and not self._explicit_mode)

    @property
    def explicit_mode(self) -> bool:
        return self._explicit_mode

    @property
    def has_buffered_text(self) -> bool:
        return bool(sanitize_message_breaks(self._buffer).strip())

    def suppress(self) -> None:
        """Permanently stop streaming emission (e.g. worker dispatched or policy denied)."""
        self._suppressed = True

    def begin_tool_call(self) -> None:
        """Pause streaming while a non-dispatch tool call runs, clearing unemitted pre-tool scratch."""
        if self._suppressed or self._finished:
            return
        self._tool_paused = True
        self._buffer = ""
        if self._emitted_count == 0:
            self._total_seen_chars = 0
            self._fallback_bypass = self._hard_disabled
            self._explicit_mode = False

    def end_tool_call(self) -> None:
        """Resume streaming segmentation once non-dispatch tool call(s) finish."""
        if not self._suppressed:
            self._tool_paused = False

    def feed(self, chunk: str) -> list[str]:
        """Consume one streaming text piece and return any newly completed safe bubbles."""
        if self._finished or not chunk or self._suppressed:
            return []
        if self._tool_paused:
            self._tool_paused = False

        normalized_chunk = _normalize_newlines(chunk)
        self._buffer += normalized_chunk
        self._total_seen_chars += len(normalized_chunk)

        if self._hard_disabled:
            return []

        if self._emitted_count >= max(1, self.config.max_bubbles) - 1:
            if not self._explicit_mode and has_explicit_break(self._buffer, streaming=True):
                self._explicit_mode = True
            return []

        if not self._explicit_mode and has_explicit_break(self._buffer, streaming=True):
            self._explicit_mode = True

        if self._explicit_mode:
            return self._drain_explicit_ready()

        if self._fallback_bypass:
            return []

        if self._total_seen_chars > self.config.max_total_chars or is_structured_block(self._buffer):
            self._fallback_bypass = True
            return []

        return self._drain_fallback_ready()

    def _drain_explicit_ready(self) -> list[str]:
        ready: list[str] = []
        max_early = max(1, self.config.max_bubbles) - 1
        while self._emitted_count < max_early:
            spans = find_explicit_break_spans(self._buffer, streaming=True)
            if not spans:
                break
            start, end = spans[0]
            head = self._buffer[:start].strip()
            tail = self._buffer[end:]
            if not head:
                self._buffer = tail
                continue
            if has_unclosed_fence(head) or has_unclosed_inline_code(head):
                break
            if is_lead_in_paragraph(head):
                # Keep lead-in colon sentence glued to whatever follows the break tag.
                self._buffer = f"{head}\n\n{tail.lstrip()}"
                continue
            if len(head) < self.config.min_first_chars and not _is_standalone_card_or_attachment(head):
                self._buffer = f"{head}\n\n{tail.lstrip()}"
                continue
            # Wait for at least 1 real non-tag character after the break so trailing `<message_break/>`
            # at EOF never triggers an empty tail, and partial consecutive tags never split prematurely.
            tail_stripped = tail.lstrip()
            if not tail_stripped or _is_partial_break_tag(tail_stripped):
                break
            if _EXPLICIT_SPLIT_RE.match(tail_stripped):
                # Collapse consecutive tags cleanly and check what follows.
                next_m = _EXPLICIT_SPLIT_RE.match(tail_stripped)
                assert next_m is not None
                self._buffer = f"{head}<message_break/>{tail_stripped[next_m.end():]}"
                continue
            ready.append(head)
            self._emitted_count += 1
            self._buffer = tail
        return ready

    def _drain_fallback_ready(self) -> list[str]:
        ready: list[str] = []
        working = self._buffer
        max_early = max(1, self.config.max_bubbles) - 1
        while self._emitted_count < max_early:
            match = _PARAGRAPH_SPLIT_RE.search(working)
            if match is None:
                break
            head = working[: match.start()].strip()
            tail = working[match.end() :]
            if not head:
                working = tail
                continue
            if _has_trailing_partial_break_tag(head):
                break
            if (
                has_unclosed_fence(head)
                or has_unclosed_inline_code(head)
                or is_structured_block(head)
            ):
                self._fallback_bypass = True
                break
            if is_lead_in_paragraph(head):
                break
            tail_stripped = tail.strip()
            if _looks_like_structured_start(tail_stripped):
                if is_structured_block(tail_stripped):
                    self._fallback_bypass = True
                break
            if len(tail_stripped) < self.config.lookahead_chars:
                break
            min_len = self.config.min_first_chars if self._emitted_count == 0 else self.config.min_bubble_chars
            if len(head) < min_len:
                break
            if self._emitted_count == 0 and (len(head) + len(tail_stripped)) < self.config.min_total_chars_for_split:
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

        raw = _normalize_newlines(self._buffer).strip()
        self._buffer = ""
        if not raw:
            return []

        if self._hard_disabled:
            cleaned = sanitize_message_breaks(raw).strip()
            if not cleaned:
                return []
            self._emitted_count += 1
            return [cleaned]

        if self._explicit_mode or has_explicit_break(raw):
            self._explicit_mode = True
            remaining_slots = max(1, self.config.max_bubbles - self._emitted_count)
            bubbles = split_into_bubbles(
                raw,
                self.config,
                max_bubbles_override=remaining_slots,
                allow_leading_bypass=False,
            )
            self._emitted_count += len(bubbles)
            return bubbles

        if self._fallback_bypass:
            cleaned = sanitize_message_breaks(raw).strip()
            if not cleaned:
                return []
            self._emitted_count += 1
            return [cleaned]

        remaining_slots = max(1, self.config.max_bubbles - self._emitted_count)
        bubbles = split_into_bubbles(
            raw,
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
    wake_event: asyncio.Event | None = None,
) -> bool:
    """Sleep up to `seconds`, returning `True` immediately if `should_abort()` becomes True
    or `wake_event` is set while aborting.
    """
    if seconds <= 0.0:
        return should_abort()
    deadline = time.monotonic() + seconds
    step = max(0.01, float(poll_interval_s))
    while True:
        if should_abort():
            return True
        if wake_event is not None and wake_event.is_set():
            return should_abort()
        remaining = deadline - time.monotonic()
        if remaining <= 0.0:
            return should_abort()
        wait_for = min(step, remaining)
        if wake_event is not None:
            try:
                await asyncio.wait_for(wake_event.wait(), timeout=wait_for)
            except asyncio.TimeoutError:
                pass
        else:
            await asyncio.sleep(wait_for)

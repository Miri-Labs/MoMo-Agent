"""Pluggable chat feedback bus, anti-drift aggregator, periodic consolidator, and learned-preference store.

Provider/Backend agnostic (works identically on DSH/SuperAgent and Antigravity ACP).
Privacy invariant: logging never records message content, option text, reasons, or rule text.
"""
from __future__ import annotations

from collections import defaultdict
from contextlib import closing
from dataclasses import dataclass, field
import datetime as _dt
import hashlib
import json
import logging
import math
from pathlib import Path
import re
import sqlite3
import sys
import threading
import time
from typing import Any, Protocol, runtime_checkable
import uuid

log = logging.getLogger("momo.chat_feedback")

# ── Constants & Hard Guardrail Budgets ─────────────────────────────────────────

HALF_LIFE_DAYS = 14.0
COLD_ARCHIVE_DAYS = 45.0
LOOKBACK_DAYS_DEFAULT = 30
IDLE_CONSOLIDATE_MIN_EVENTS = 5
IDLE_CONSOLIDATE_MAX_AGE_SECONDS = 24 * 3600
CONSOLIDATE_FAILURE_BACKOFFS = (900.0, 3600.0, 21600.0)  # 15m -> 1h -> 6h
CONSOLIDATE_DAILY_MAX_RUNS = 6
CONSOLIDATE_POISON_THRESHOLD = 3

THUMBS_UP_PROMOTE_MIN_DAYS = 2
THUMBS_UP_PROMOTE_MIN_HITS = 2
CHOICE_PROCEED_PROMOTE_MIN_DAYS = 2
CHOICE_PROCEED_PROMOTE_MIN_HITS = 2
DECLINE_PATTERN_MIN_DAYS = 2
DECLINE_PATTERN_MIN_HITS = 3
EXPLICIT_REASON_MIN_CHARS = 4

LEARNINGS_HOT_MAX_CHARS = 1200
PROACTIVE_PREFERENCES_HOT_MAX_CHARS = 1800

ALLOWED_TARGET_FILES = frozenset({"PROACTIVE_PREFERENCES.md", "LEARNINGS.md", "USER.md"})
ALLOWED_CATEGORIES = frozenset({"decision", "thumb", "observing"})

# Signal priority pyramid: higher priority may override lower priority; never vice versa.
SIGNAL_PRIORITY = {
    "user_explicit": 100,
    "choice_decline_reason": 80,
    "choice_repeated": 60,
    "thumbs_up_repeated": 40,
    "implicit_engagement": 20,
}

# Rule source_priority hierarchy persisted on feedback_learned_rules.
RULE_PRIORITY = {
    "user_edited": 100,
    "explicit_reason": 80,
    "repeated_decision": 60,
    "repeated_thumb": 40,
    "implicit": 20,
}

MANAGED_BLOCK_START = "<!-- momo-fb:start -->"
MANAGED_BLOCK_END = "<!-- momo-fb:end -->"
ARCHIVE_BLOCK_START = "<!-- momo-fb-archive:start -->"
ARCHIVE_BLOCK_END = "<!-- momo-fb-archive:end -->"

_MANAGED_HEADING_BY_FILE = {
    "LEARNINGS.md": "## 学到的偏好",
    "PROACTIVE_PREFERENCES.md": "## 近期学到的互动偏好",
}
_COLD_ARCHIVE_HEADING = "## 历史归档"
_HOT_STOP_HEADINGS = ("## 历史归档", "## 观察池", "## Archive", "## Archived", "## Observing")
_RULE_MARKER_RE = re.compile(r"\s*<!--\s*momo-fb:([A-Za-z0-9_.:-]+)\s*-->\s*$")
_ANY_RULE_MARKER_RE = re.compile(r"<!--\s*momo-fb:([A-Za-z0-9_.:-]+)\s*-->")
_SOURCE_TAG_SUFFIX_RE = re.compile(r"\s*[（(](?:来自[^）)]{1,48}|已编辑)[）)]\s*$")
_CONFIRM_PREFIX_LITERAL = "我确认授权执行这一项："
_HOST_GRANT_TOKEN_RE = re.compile(r"(我确认授权执行这一项：\s*)\[#[0-9a-f]{12}\]")
_RAW_GRANT_TAG_RE = re.compile(r"\[#[0-9a-f]{12}\]")
_NON_WORD_NORM_RE = re.compile(r"[\s`*_~#>\-\[\]()（）【】「」『』\"'‘’“”。，、；：！？.,;:!?]+")
_FENCED_JSON_ONLY_RE = re.compile(r"^```(?:json)?[ \t]*\r?\n([\s\S]*?)\r?\n```$", re.IGNORECASE)

_THUMB_DOMAIN_RULES: tuple[tuple[str, tuple[str, ...]], ...] = (
    ("code", ("代码", "函数", "报错", "异常", "编译", "单测", "提交", "分支", "pr", "bug", "sql", "api", "diff", "swift", "python", "kotlin")),
    ("schedule", ("日程", "日历", "会议", "例会", "改期", "排期", "会邀", "参会", "17:00", "10:00", "明天", "会前")),
    ("todo", ("待办", "提醒", "清单", "任务", "截止", "跟进", "闹钟", "备忘")),
    ("summary", ("总结", "汇总", "纪要", "周报", "复盘", "要点", "结论", "梳理", "脉络", "晨报")),
    ("recording", ("录音", "转录", "转写", "说话人", "声纹", "原音")),
    ("writing", ("起草", "邮件", "回复", "文案", "润色", "草稿", "飞书", "私聊")),
    ("research", ("调研", "对比", "方案", "架构", "分析", "评审", "评估", "排障", "根因")),
    ("travel", ("航班", "机票", "高铁", "酒店", "行程", "出行", "路线", "打车")),
    ("health", ("睡眠", "运动", "心率", "电量", "作息", "体检", "步数")),
)

CONSOLIDATION_JSON_SCHEMA: dict[str, Any] = {
    "type": "object",
    "required": ["operations"],
    "properties": {
        "operations": {
            "type": "array",
            "items": {
                "type": "object",
                "required": ["op", "bucket_key"],
                "properties": {
                    "op": {
                        "type": "string",
                        "enum": [
                            "add_proposal",
                            "add_observing",
                            "strengthen_rule",
                            "weaken_rule",
                            "supersede_rule",
                        ],
                    },
                    "bucket_key": {"type": "string"},
                    "topic": {"type": "string"},
                    "rule_id": {"type": "string"},
                    "old_rule_id": {"type": "string"},
                    "rule_text": {"type": "string"},
                    "target_file": {
                        "type": "string",
                        "enum": ["PROACTIVE_PREFERENCES.md", "LEARNINGS.md", "USER.md"],
                    },
                    "category": {"type": "string", "enum": ["decision", "thumb", "observing"]},
                    "source_tag": {"type": "string"},
                    "evidence_quote": {"type": "string"},
                    "explicit_reason": {"type": "boolean"},
                    "hit_delta": {"type": "integer"},
                    "distinct_days": {"type": "integer"},
                    "reason": {"type": "string"},
                },
            },
        },
        "notes": {"type": "string"},
    },
}


# ── Helpers ────────────────────────────────────────────────────────────────────


def _ensure_runtime_path() -> None:
    runtime_dir = str(Path(__file__).resolve().parents[1] / "Runtime")
    if runtime_dir not in sys.path:
        sys.path.insert(0, runtime_dir)


def _redact_grant_tokens(text: str) -> str:
    if not text or _CONFIRM_PREFIX_LITERAL not in text:
        return text
    return _HOST_GRANT_TOKEN_RE.sub(r"\1[#redacted]", text)


def _contains_action_confirm_marker(text: Any) -> bool:
    if not text:
        return False
    raw = str(text)
    return _CONFIRM_PREFIX_LITERAL in raw or "[#redacted]" in raw or bool(_RAW_GRANT_TAG_RE.search(raw))


def _safe_int(value: Any, default: int = 0, *, min_val: int | None = None, max_val: int | None = None) -> int:
    if isinstance(value, bool) or value is None:
        result = int(default)
    else:
        try:
            result = int(float(value))
        except (ValueError, TypeError, OverflowError):
            result = int(default)
    if min_val is not None:
        result = max(min_val, result)
    if max_val is not None:
        result = min(max_val, result)
    return result


def _parse_evidence_map(raw: str | None) -> dict[str, str]:
    if not raw:
        return {}
    try:
        parsed = json.loads(raw)
    except (ValueError, TypeError):
        return {}
    if isinstance(parsed, dict):
        return {str(k): str(v) for k, v in parsed.items() if str(k).strip() and str(v).strip()}
    if isinstance(parsed, list):
        return {str(x): "unknown" for x in parsed if str(x).strip()}
    return {}


def _serialize_evidence_map(evidence_map: dict[str, str]) -> str:
    ordered = dict(sorted(evidence_map.items()))
    return json.dumps(ordered, ensure_ascii=False, separators=(",", ":"))


def _merge_evidence(
    existing_map: dict[str, str],
    incoming_map: dict[str, str],
    *,
    existing_hits: int = 0,
    existing_days: int = 0,
) -> tuple[dict[str, str], int, int, int]:
    """Deterministically merge evidence ID->day maps so hit_count and distinct_days never inflate on reruns."""
    added_count = sum(1 for k in incoming_map if k not in existing_map)
    merged = {**existing_map, **incoming_map}
    if existing_map:
        hits = len(merged)
        days = len({d for d in merged.values() if d and d != "unknown"}) or 1
    else:
        hits = (existing_hits + added_count) if existing_hits > 0 else len(merged)
        inferred_days = len({d for d in merged.values() if d and d != "unknown"})
        days = max(existing_days, inferred_days) if existing_days > 0 else max(1, inferred_days)
    return merged, max(1, hits), max(1, days), added_count


def _derive_thumb_topic(
    origin: str,
    *,
    card_topic: str = "",
    response_shape: str = "",
    assistant_excerpt: str = "",
    user_excerpt: str = "",
) -> str:
    """Assign a semantically discriminating topic bucket to thumbs-up signals so unrelated likes never collide."""
    clean_origin = _NON_WORD_NORM_RE.sub("_", str(origin or "chat").strip()).strip("_").lower() or "chat"
    clean_card = _NON_WORD_NORM_RE.sub("_", str(card_topic or "").strip()).strip("_").lower()
    if clean_card:
        return f"thumb:{clean_origin}:topic:{clean_card[:40]}"

    combined = f"{assistant_excerpt} {user_excerpt}".lower()
    domain = "general"
    for candidate_domain, keywords in _THUMB_DOMAIN_RULES:
        if any(kw in combined for kw in keywords):
            domain = candidate_domain
            break

    shape = str(response_shape or "").strip().lower()
    if shape not in ("code_block", "table", "checklist", "structured", "detailed", "concise"):
        if "```" in assistant_excerpt:
            shape = "code_block"
        elif "|" in assistant_excerpt and "---" in assistant_excerpt:
            shape = "table"
        elif re.search(r"(?:^|\s)(?:[-*+•]|\d+[.)])\s+", assistant_excerpt):
            shape = "checklist"
        elif len(assistant_excerpt.strip()) >= 220:
            shape = "detailed"
        else:
            shape = "concise"
    return f"thumb:{clean_origin}:{domain}:{shape}"


def _local_day_key(ts: float) -> str:
    try:
        return _dt.datetime.fromtimestamp(float(ts)).astimezone().strftime("%Y-%m-%d")
    except (OSError, OverflowError, ValueError):
        return _dt.datetime.fromtimestamp(0, tz=_dt.timezone.utc).strftime("%Y-%m-%d")


def rule_signature(target_file: str, rule_text: str) -> str:
    """Deterministic canonical signature for dedupe and revoked-rule tombstone matching."""
    cleaned = _RULE_MARKER_RE.sub("", str(rule_text or "").strip())
    cleaned = _SOURCE_TAG_SUFFIX_RE.sub("", cleaned).strip()
    if cleaned.startswith(("- ", "* ", "• ")):
        cleaned = cleaned[2:].strip()
    norm_text = _NON_WORD_NORM_RE.sub("", cleaned).lower()
    norm_target = str(target_file or "LEARNINGS.md").strip().upper()
    digest = hashlib.sha256(f"{norm_target}:{norm_text}".encode("utf-8")).hexdigest()[:24]
    return f"sig_{digest}"


def _rule_text_fingerprint(rule_text: str) -> str:
    cleaned = _RULE_MARKER_RE.sub("", str(rule_text or "").strip())
    cleaned = _SOURCE_TAG_SUFFIX_RE.sub("", cleaned).strip()
    if cleaned.startswith(("- ", "* ", "• ")):
        cleaned = cleaned[2:].strip()
    return _NON_WORD_NORM_RE.sub("", cleaned).lower()


def extract_hot_learnings(markdown: str | None, *, max_chars: int = LEARNINGS_HOT_MAX_CHARS) -> str:
    """Extract only the active hot-injection section of LEARNINGS.md within the hard char cap."""
    raw = str(markdown or "").strip()
    if not raw:
        return ""
    kept: list[str] = []
    for line in raw.splitlines():
        stripped = line.strip()
        if any(stripped.startswith(h) for h in _HOT_STOP_HEADINGS):
            break
        kept.append(line)
    active = "\n".join(kept).strip()
    if not active:
        return ""
    if len(active) <= max_chars:
        return active
    return active[: max(0, max_chars - 1)].rstrip() + "…"


def _open_conversation_db(data_dir: Path, *, readonly: bool = False) -> sqlite3.Connection | None:
    db_path = Path(data_dir) / "runtime" / "conversation.sqlite"
    if readonly and not db_path.is_file():
        return None
    if readonly:
        conn = sqlite3.connect(f"{db_path.as_uri()}?mode=ro", uri=True, timeout=5.0)
        conn.row_factory = sqlite3.Row
        return conn
    db_path.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(str(db_path), timeout=5.0)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA busy_timeout=5000")
    _ensure_runtime_path()
    from conversation_store import ensure_chat_feedback_schema

    ensure_chat_feedback_schema(conn)
    return conn


def _table_exists(conn: sqlite3.Connection, table_name: str) -> bool:
    row = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
        (table_name,),
    ).fetchone()
    return row is not None


def _time_decay(age_seconds: float, *, half_life_days: float = HALF_LIFE_DAYS) -> float:
    days = max(0.0, float(age_seconds)) / 86400.0
    return math.pow(0.5, days / max(0.1, float(half_life_days)))


# ── 1. Unified Signal Bus (Protocol + Registry + 3 Built-in Sources) ───────────


@dataclass(frozen=True)
class FeedbackSignal:
    """Normalized user feedback signal emitted by any pluggable FeedbackSignalSource."""

    source: str
    signal_type: str
    disposition: str
    topic: str
    summary: str
    reason: str
    context_excerpt: str
    created_at: float
    day_key: str
    weight: float
    event_seq: int = 0
    message_id: str = ""
    card_key: str = ""
    card_kind: str = ""
    origin_kind: str = "chat"
    priority_tier: int = SIGNAL_PRIORITY["implicit_engagement"]
    undistilled: bool = False


@runtime_checkable
class FeedbackSignalSource(Protocol):
    """Pluggable signal collector feeding FeedbackAggregator and FeedbackConsolidator."""

    name: str

    def collect(
        self,
        data_dir: Path,
        *,
        since_ts: float,
        now_ts: float,
    ) -> list[FeedbackSignal]: ...


class ChatFeedbackSource:
    """Reads net-settled thumbs-up reactions and choice card decisions from conversation.sqlite."""

    name = "chat"

    def collect(
        self,
        data_dir: Path,
        *,
        since_ts: float,
        now_ts: float,
    ) -> list[FeedbackSignal]:
        conn = _open_conversation_db(Path(data_dir), readonly=True)
        if conn is None:
            return []
        try:
            with closing(conn):
                if not _table_exists(conn, "chat_feedback_events"):
                    return []
                active_reactions = {
                    row["message_id"]: row["reaction"]
                    for row in conn.execute("SELECT message_id, reaction FROM chat_message_reactions").fetchall()
                } if _table_exists(conn, "chat_message_reactions") else {}
                rows = conn.execute(
                    """SELECT seq, operation_id, event_type, message_id, card_key, disposition,
                              payload_json, context_json, created_at, distilled_at
                       FROM chat_feedback_events
                       WHERE created_at >= ? AND created_at <= ?
                       ORDER BY seq ASC""",
                    (float(since_ts), float(now_ts) + 60.0),
                ).fetchall()
        except Exception as exc:
            log.warning("ChatFeedbackSource failed reading events: %s", type(exc).__name__)
            return []

        # Net-settlement pass 1: group reactions by message_id so cleared thumbs-up are completely removed.
        latest_reaction_event: dict[str, sqlite3.Row] = {}
        # Group choice decisions by (message_id, card_key), folding later choice_reason_updated events.
        choice_events: dict[tuple[str, str], dict[str, Any]] = {}

        for row in rows:
            etype = row["event_type"]
            mid = str(row["message_id"])
            if etype in ("reaction_set", "reaction_cleared"):
                latest_reaction_event[mid] = row
            elif etype == "choice_decided":
                ckey = str(row["card_key"] or "")
                try:
                    payload = json.loads(row["payload_json"] or "{}")
                except (ValueError, TypeError):
                    payload = {}
                try:
                    ctx = json.loads(row["context_json"] or "{}")
                except (ValueError, TypeError):
                    ctx = {}
                choice_events[(mid, ckey)] = {
                    "row": row,
                    "payload": payload if isinstance(payload, dict) else {},
                    "ctx": ctx if isinstance(ctx, dict) else {},
                    "reason": str((payload or {}).get("reason") or "").strip(),
                    "max_seq": int(row["seq"]),
                    "undistilled": row["distilled_at"] is None,
                    "created_at": float(row["created_at"]),
                }
            elif etype == "choice_reason_updated":
                ckey = str(row["card_key"] or "")
                try:
                    payload = json.loads(row["payload_json"] or "{}")
                except (ValueError, TypeError):
                    payload = {}
                try:
                    ctx = json.loads(row["context_json"] or "{}")
                except (ValueError, TypeError):
                    ctx = {}
                entry = choice_events.get((mid, ckey))
                new_reason = str((payload or {}).get("reason") or "").strip()
                if entry is None:
                    choice_events[(mid, ckey)] = {
                        "row": row,
                        "payload": payload if isinstance(payload, dict) else {},
                        "ctx": ctx if isinstance(ctx, dict) else {},
                        "reason": new_reason,
                        "max_seq": int(row["seq"]),
                        "undistilled": row["distilled_at"] is None,
                        "created_at": float(row["created_at"]),
                    }
                else:
                    entry["reason"] = new_reason
                    entry["max_seq"] = max(entry["max_seq"], int(row["seq"]))
                    if row["distilled_at"] is None:
                        entry["undistilled"] = True

        signals: list[FeedbackSignal] = []

        # Collect non-action_confirm card topics per message_id so thumbs-up on card messages inherit semantic topic.
        card_topic_by_mid: dict[str, str] = {}
        for (mid, _ckey), entry in choice_events.items():
            payload = entry["payload"]
            if str(payload.get("card_kind") or "").strip().lower() == "action_confirm":
                continue
            ct = str(payload.get("card_topic") or "").strip()
            if ct and mid not in card_topic_by_mid:
                card_topic_by_mid[mid] = ct

        # Emit net-positive thumbs-up signals (strictly excluding cleared reactions).
        for mid, row in latest_reaction_event.items():
            if row["event_type"] != "reaction_set":
                continue
            if active_reactions.get(mid) != "thumbs_up":
                continue
            try:
                payload = json.loads(row["payload_json"] or "{}")
            except (ValueError, TypeError):
                payload = {}
            try:
                ctx = json.loads(row["context_json"] or "{}")
            except (ValueError, TypeError):
                ctx = {}
            origin = str(ctx.get("origin_kind") or "chat")
            assistant_ex = _redact_grant_tokens(str(ctx.get("assistant_excerpt") or ""))[:240]
            user_ex = _redact_grant_tokens(str(ctx.get("user_prompt_excerpt") or ""))[:160]
            note = _redact_grant_tokens(str(payload.get("note") or "").strip())[:240]
            created = float(row["created_at"])
            context_excerpt = f"用户: {user_ex} | 回复: {assistant_ex}" if user_ex else assistant_ex
            thumb_card_topic = str(ctx.get("card_topic") or card_topic_by_mid.get(mid) or "").strip()
            thumb_topic = _derive_thumb_topic(
                origin,
                card_topic=thumb_card_topic,
                response_shape=str(ctx.get("response_shape") or ""),
                assistant_excerpt=assistant_ex,
                user_excerpt=user_ex,
            )
            signals.append(
                FeedbackSignal(
                    source=self.name,
                    signal_type="thumbs_up",
                    disposition="positive",
                    topic=thumb_topic,
                    summary=assistant_ex[:120] or "赞成助手回复",
                    reason=note,
                    context_excerpt=context_excerpt[:400],
                    created_at=created,
                    day_key=_local_day_key(created),
                    weight=1.0,
                    event_seq=int(row["seq"]),
                    message_id=mid,
                    origin_kind=origin,
                    priority_tier=SIGNAL_PRIORITY["thumbs_up_repeated"],
                    undistilled=row["distilled_at"] is None,
                )
            )

        # Emit structured choice card decisions (skip host escalation action_confirm grants).
        for (mid, ckey), entry in choice_events.items():
            row = entry["row"]
            payload = entry["payload"]
            ctx = entry["ctx"]
            card_kind = str(payload.get("card_kind") or "choice").strip().lower()
            if card_kind == "action_confirm":
                continue
            # Defense-in-depth: never learn from host escalation grant cards even if legacy rows had card_kind='choice'.
            if any(
                _contains_action_confirm_marker(val)
                for val in (
                    payload.get("reply_text"),
                    payload.get("card_title"),
                    *(payload.get("selected_labels") or ()),
                    *(payload.get("unselected_labels") or ()),
                )
            ):
                continue
            raw_disp = str(row["disposition"] or "").strip().lower()
            if raw_disp == "proceed":
                sig_type = "choice_proceed"
                disp = "positive"
                priority = SIGNAL_PRIORITY["choice_repeated"]
                base_weight = 1.4
            elif raw_disp in ("decline", "defer"):
                sig_type = "choice_decline" if raw_disp == "decline" else "choice_defer"
                disp = "negative"
                has_explicit_reason = len(entry["reason"]) >= EXPLICIT_REASON_MIN_CHARS
                priority = (
                    SIGNAL_PRIORITY["choice_decline_reason"]
                    if has_explicit_reason
                    else SIGNAL_PRIORITY["choice_repeated"]
                )
                base_weight = 2.0 if has_explicit_reason else 1.2
            else:
                continue
            topic = str(payload.get("card_topic") or "").strip() or _derive_topic_from_title(
                str(payload.get("card_title") or ""),
                str(ctx.get("origin_kind") or "chat"),
            )
            labels = [str(x).strip() for x in (payload.get("selected_labels") or []) if str(x).strip()]
            title = _redact_grant_tokens(str(payload.get("card_title") or "").strip())
            summary = " · ".join(p for p in (title, ", ".join(labels)) if p)[:180] or sig_type
            assistant_ex = _redact_grant_tokens(str(ctx.get("assistant_excerpt") or ""))[:240]
            created = entry["created_at"]
            signals.append(
                FeedbackSignal(
                    source=self.name,
                    signal_type=sig_type,
                    disposition=disp,
                    topic=topic,
                    summary=summary,
                    reason=_redact_grant_tokens(entry["reason"])[:300],
                    context_excerpt=assistant_ex,
                    created_at=created,
                    day_key=_local_day_key(created),
                    weight=base_weight,
                    event_seq=entry["max_seq"],
                    message_id=mid,
                    card_key=ckey,
                    card_kind=card_kind,
                    origin_kind=str(ctx.get("origin_kind") or "chat"),
                    priority_tier=priority,
                    undistilled=entry["undistilled"],
                )
            )

        signals.sort(key=lambda s: (s.created_at, s.event_seq))
        return signals


def _derive_topic_from_title(title: str, origin_kind: str) -> str:
    clean = _NON_WORD_NORM_RE.sub("_", str(title or "").strip()).strip("_").lower()
    if clean:
        return f"{origin_kind}:{clean[:32]}"
    return f"{origin_kind}:general"


class ReadingTodoFeedbackSource:
    """Reads explicit Today reading_feedback and todo_feedback from runtime/interest_reading.sqlite."""

    name = "reading_todo"

    def collect(
        self,
        data_dir: Path,
        *,
        since_ts: float,
        now_ts: float,
    ) -> list[FeedbackSignal]:
        db_path = Path(data_dir) / "runtime" / "interest_reading.sqlite"
        if not db_path.is_file():
            return []
        signals: list[FeedbackSignal] = []
        try:
            with closing(sqlite3.connect(f"{db_path.as_uri()}?mode=ro", uri=True, timeout=5.0)) as conn:
                conn.row_factory = sqlite3.Row
                if _table_exists(conn, "reading_feedback"):
                    for row in conn.execute(
                        """SELECT title, topic_slug, action, created_at
                           FROM reading_feedback
                           WHERE created_at >= ? AND created_at <= ?
                           ORDER BY created_at DESC LIMIT 60""",
                        (float(since_ts), float(now_ts) + 60.0),
                    ).fetchall():
                        action = str(row["action"] or "").strip().lower()
                        if action not in ("saved", "dismissed", "opened"):
                            continue
                        created = float(row["created_at"] or 0.0)
                        topic = f"reading:{str(row['topic_slug'] or 'general').strip()[:40]}"
                        disp = "negative" if action == "dismissed" else "positive"
                        weight = 0.9 if action in ("saved", "dismissed") else 0.4
                        signals.append(
                            FeedbackSignal(
                                source=self.name,
                                signal_type=f"reading_{action}",
                                disposition=disp,
                                topic=topic,
                                summary=str(row["title"] or "")[:120],
                                reason="",
                                context_excerpt=f"今日阅读({action}): {str(row['title'] or '')[:120]}",
                                created_at=created,
                                day_key=_local_day_key(created),
                                weight=weight,
                                origin_kind="today_reading",
                                priority_tier=SIGNAL_PRIORITY["implicit_engagement"],
                            )
                        )
                if _table_exists(conn, "todo_feedback"):
                    for row in conn.execute(
                        """SELECT category, title, source, action, created_at
                           FROM todo_feedback
                           WHERE created_at >= ? AND created_at <= ?
                           ORDER BY created_at DESC LIMIT 60""",
                        (float(since_ts), float(now_ts) + 60.0),
                    ).fetchall():
                        action = str(row["action"] or "").strip().lower()
                        if action not in ("confirmed", "delegated", "completed", "dismissed", "manual_added"):
                            continue
                        created = float(row["created_at"] or 0.0)
                        cat = str(row["category"] or "work").strip().lower()
                        disp = "negative" if action == "dismissed" else "positive"
                        signals.append(
                            FeedbackSignal(
                                source=self.name,
                                signal_type=f"todo_{action}",
                                disposition=disp,
                                topic=f"todo:{cat}",
                                summary=str(row["title"] or "")[:120],
                                reason="",
                                context_excerpt=f"今日待办({cat}/{action}): {str(row['title'] or '')[:120]}",
                                created_at=created,
                                day_key=_local_day_key(created),
                                weight=0.9 if action in ("delegated", "dismissed") else 0.6,
                                origin_kind="today_todo",
                                priority_tier=SIGNAL_PRIORITY["implicit_engagement"],
                            )
                        )
        except Exception as exc:
            log.warning("ReadingTodoFeedbackSource failed reading feedback: %s", type(exc).__name__)
        return signals


class SpeakerProposalFeedbackSource:
    """Reads explicit speaker proposal accept/reject decisions from context/context.sqlite."""

    name = "speaker_proposal"

    def collect(
        self,
        data_dir: Path,
        *,
        since_ts: float,
        now_ts: float,
    ) -> list[FeedbackSignal]:
        db_path = Path(data_dir) / "context" / "context.sqlite"
        if not db_path.is_file():
            return []
        signals: list[FeedbackSignal] = []
        try:
            with closing(sqlite3.connect(f"{db_path.as_uri()}?mode=ro", uri=True, timeout=5.0)) as conn:
                conn.row_factory = sqlite3.Row
                if not _table_exists(conn, "speaker_proposals"):
                    return []
                for row in conn.execute(
                    """SELECT state, payload, created
                       FROM speaker_proposals
                       WHERE state IN ('applied', 'rejected') AND created >= ? AND created <= ?
                       ORDER BY created DESC LIMIT 40""",
                    (float(since_ts), float(now_ts) + 60.0),
                ).fetchall():
                    state = str(row["state"])
                    created = float(row["created"] or 0.0)
                    try:
                        payload = json.loads(row["payload"] or "{}")
                    except (ValueError, TypeError):
                        payload = {}
                    to_speaker = str(payload.get("to_speaker") or "").strip()
                    importance = str(payload.get("importance") or "recurring").strip()
                    signals.append(
                        FeedbackSignal(
                            source=self.name,
                            signal_type=f"speaker_{state}",
                            disposition="positive" if state == "applied" else "negative",
                            topic=f"speaker_proposal:{importance}",
                            summary=f"声纹标注提案({state}): {to_speaker}"[:120],
                            reason="",
                            context_excerpt=f"speaker_proposal:{state} ({importance})",
                            created_at=created,
                            day_key=_local_day_key(created),
                            weight=1.0,
                            origin_kind="speaker_proposal",
                            priority_tier=SIGNAL_PRIORITY["implicit_engagement"],
                        )
                    )
        except Exception as exc:
            log.warning("SpeakerProposalFeedbackSource failed reading proposals: %s", type(exc).__name__)
        return signals


class FeedbackSignalRegistry:
    """HuggingFace-style explicit registry of FeedbackSignalSource collectors."""

    def __init__(self, sources: tuple[FeedbackSignalSource, ...] = ()) -> None:
        self._lock = threading.RLock()
        self._sources: dict[str, FeedbackSignalSource] = {}
        for src in sources:
            self.register(src)

    def register(self, source: FeedbackSignalSource) -> None:
        key = str(getattr(source, "name", "") or "").strip()
        if not key:
            raise ValueError("FeedbackSignalSource must declare a non-empty name")
        with self._lock:
            self._sources[key] = source

    def unregister(self, name: str) -> None:
        with self._lock:
            self._sources.pop(str(name or "").strip(), None)

    def sources(self) -> tuple[FeedbackSignalSource, ...]:
        with self._lock:
            return tuple(self._sources.values())

    def collect_all(
        self,
        data_dir: Path,
        *,
        since_ts: float,
        now_ts: float,
    ) -> list[FeedbackSignal]:
        collected: list[FeedbackSignal] = []
        for src in self.sources():
            try:
                collected.extend(src.collect(Path(data_dir), since_ts=since_ts, now_ts=now_ts))
            except Exception as exc:
                log.warning("FeedbackSignalSource %s failed: %s", src.name, type(exc).__name__)
        collected.sort(key=lambda s: (s.created_at, s.event_seq))
        return collected


DEFAULT_SIGNAL_REGISTRY = FeedbackSignalRegistry(
    (
        ChatFeedbackSource(),
        ReadingTodoFeedbackSource(),
        SpeakerProposalFeedbackSource(),
    )
)


# ── 2. Zero-Token Deterministic Aggregator & 6 Hard Guardrails ─────────────────


@dataclass
class AggregatedBucket:
    """Deterministic time-decayed aggregation of signals sharing one direction and topic."""

    key: str
    source: str
    category: str  # "decision" | "thumb" | "auxiliary"
    direction: str  # "positive" | "negative"
    topic: str
    hit_count: int
    distinct_days: int
    decayed_score: float
    latest_ts: float
    priority_tier: int
    disposition: str = ""  # "proceed" | "decline" | "defer" | "thumbs_up" | "auxiliary"
    has_explicit_reason: bool = False
    explicit_reasons: list[str] = field(default_factory=list)
    samples: list[dict[str, Any]] = field(default_factory=list)
    evidence_map: dict[str, str] = field(default_factory=dict)
    evidence_seqs: list[int] = field(default_factory=list)
    promotion_eligible: bool = False
    observing_only: bool = False
    instance_decline: bool = False
    gentle_throttle: bool = False
    undistilled_hits: int = 0

    def to_dict(self) -> dict[str, Any]:
        return {
            "key": self.key,
            "source": self.source,
            "category": self.category,
            "direction": self.direction,
            "disposition": self.disposition,
            "topic": self.topic,
            "hit_count": self.hit_count,
            "distinct_days": self.distinct_days,
            "decayed_score": round(self.decayed_score, 3),
            "latest_ts": round(self.latest_ts, 3),
            "priority_tier": self.priority_tier,
            "has_explicit_reason": self.has_explicit_reason,
            "explicit_reasons": list(self.explicit_reasons[:4]),
            "samples": list(self.samples[:4]),
            "evidence_seqs": list(self.evidence_seqs[-16:]),
            "promotion_eligible": self.promotion_eligible,
            "observing_only": self.observing_only,
            "instance_decline": self.instance_decline,
            "gentle_throttle": self.gentle_throttle,
            "undistilled_hits": self.undistilled_hits,
        }


@dataclass
class AggregationReport:
    """Deterministic zero-token aggregation output with guardrail classifications."""

    now_ts: float
    since_ts: float
    through_seq: int
    total_signals: int
    undistilled_effective_count: int
    promotion_candidates: list[AggregatedBucket]
    observing_items: list[AggregatedBucket]
    instance_declines: list[AggregatedBucket]
    repeated_decline_topics: list[AggregatedBucket]
    auxiliary_signals: list[AggregatedBucket]

    def all_buckets_by_key(self) -> dict[str, AggregatedBucket]:
        buckets: dict[str, AggregatedBucket] = {}
        for group in (
            self.promotion_candidates,
            self.observing_items,
            self.instance_declines,
            self.repeated_decline_topics,
            self.auxiliary_signals,
        ):
            for b in group:
                buckets[b.key] = b
        return buckets

    def to_digest(self, *, revoked_rules: list[dict[str, Any]] = (), active_rules: list[dict[str, Any]] = ()) -> dict[str, Any]:
        return {
            "through_seq": self.through_seq,
            "total_signals": self.total_signals,
            "undistilled_effective_count": self.undistilled_effective_count,
            "promotion_candidates": [b.to_dict() for b in self.promotion_candidates[:12]],
            "observing_items": [b.to_dict() for b in self.observing_items[:8]],
            "instance_declines": [b.to_dict() for b in self.instance_declines[:8]],
            "repeated_decline_topics": [b.to_dict() for b in self.repeated_decline_topics[:8]],
            "auxiliary_signals": [b.to_dict() for b in self.auxiliary_signals[:6]],
            "active_rules": [
                {
                    "id": r["id"],
                    "target_file": r["target_file"],
                    "rule_text": r["rule_text"],
                    "category": r["category"],
                    "hit_count": r["hit_count"],
                    "distinct_days": r["distinct_days"],
                    "user_edited": bool(r["user_edited"]),
                    "source_priority": _safe_int(r.get("source_priority"), RULE_PRIORITY["implicit"]),
                    "bucket_topic": str(r.get("bucket_topic") or ""),
                }
                for r in active_rules[:16]
            ],
            "revoked_rules": [
                {"target_file": r["target_file"], "rule_text": r["rule_text"]}
                for r in revoked_rules[:16]
            ],
            "guardrails": {
                "bucket_key_required": "Every operation MUST include the exact `bucket_key` from the digest buckets above.",
                "single_thumbs_up_policy": "Single reasonless thumbs-up stays in observing pool; NEVER promote directly.",
                "cross_day_promotion": "Require >=2 distinct calendar days and >=2-3 same-direction hits, OR explicit decline reason.",
                "instance_decline_policy": "Single reasonless decline is instance-scoped; only >=3 cross-day declines on same topic allow gentle frequency/threshold tuning (never permanent opt-out).",
                "priority_pyramid": "user_edited > explicit_reason > repeated_decision > repeated_thumb > implicit",
                "revoked_tombstone": "Never resurrect any rule listed in revoked_rules.",
                "hot_budget_chars": {"LEARNINGS.md": LEARNINGS_HOT_MAX_CHARS, "PROACTIVE_PREFERENCES.md": PROACTIVE_PREFERENCES_HOT_MAX_CHARS},
            },
        }


def _signal_evidence_id(sig: FeedbackSignal) -> str:
    if sig.event_seq > 0:
        return f"{sig.source}:{sig.event_seq}"
    raw = f"{sig.source}|{sig.signal_type}|{sig.topic}|{sig.day_key}|{round(sig.created_at, 3)}|{sig.summary[:80]}"
    return f"{sig.source}:h_{hashlib.sha256(raw.encode('utf-8')).hexdigest()[:16]}"


class FeedbackAggregator:
    """Zero-token deterministic aggregator enforcing the 6 anti-drift guardrails."""

    def __init__(self, *, half_life_days: float = HALF_LIFE_DAYS) -> None:
        self.half_life_days = float(half_life_days)

    def aggregate(
        self,
        signals: list[FeedbackSignal],
        *,
        now_ts: float,
        since_ts: float = 0.0,
        revoked_signatures: set[str] | frozenset[str] = frozenset(),
    ) -> AggregationReport:
        grouped: dict[tuple[str, str, str, str], list[FeedbackSignal]] = defaultdict(list)
        max_seq = 0
        undistilled_effective = 0
        for sig in signals:
            if sig.event_seq > max_seq:
                max_seq = sig.event_seq
            if sig.source == "chat" and sig.undistilled:
                undistilled_effective += 1
            if sig.source == "chat" and sig.signal_type == "thumbs_up":
                category = "thumb"
            elif sig.source == "chat" and sig.signal_type.startswith("choice_"):
                category = "decision"
            else:
                category = "auxiliary"
            gkey = (sig.source, category, sig.disposition, sig.topic)
            grouped[gkey].append(sig)

        promotion_candidates: list[AggregatedBucket] = []
        observing_items: list[AggregatedBucket] = []
        instance_declines: list[AggregatedBucket] = []
        repeated_decline_topics: list[AggregatedBucket] = []
        auxiliary_signals: list[AggregatedBucket] = []

        for (source, category, direction, topic), items in grouped.items():
            items_sorted = sorted(items, key=lambda x: (x.created_at, x.event_seq))
            evidence_map: dict[str, str] = {}
            for x in items_sorted:
                evidence_map[_signal_evidence_id(x)] = x.day_key
            evidence_seqs = sorted({x.event_seq for x in items_sorted if x.event_seq > 0})
            distinct_days = len({x.day_key for x in items_sorted})
            hit_count = len(items_sorted)
            decayed = sum(
                x.weight * _time_decay(now_ts - x.created_at, half_life_days=self.half_life_days)
                for x in items_sorted
            )
            latest_ts = max(x.created_at for x in items_sorted)
            max_priority = max(x.priority_tier for x in items_sorted)
            explicit_reasons = list(
                dict.fromkeys(
                    x.reason.strip()
                    for x in items_sorted
                    if len(x.reason.strip()) >= EXPLICIT_REASON_MIN_CHARS
                )
            )
            undistilled_hits = sum(1 for x in items_sorted if x.undistilled)
            samples = [
                {
                    "day": x.day_key,
                    "signal_type": x.signal_type,
                    "summary": x.summary[:120],
                    **({"reason": x.reason[:180]} if x.reason else {}),
                    **({"context": x.context_excerpt[:180]} if x.context_excerpt else {}),
                }
                for x in items_sorted[-4:]
            ]

            if category == "auxiliary":
                bucket_disposition = "auxiliary"
                has_explicit = bool(explicit_reasons)
            elif category == "thumb":
                bucket_disposition = "thumbs_up"
                has_explicit = bool(explicit_reasons)
            elif direction == "negative":
                has_decline_sig = any(x.signal_type == "choice_decline" for x in items_sorted)
                bucket_disposition = "decline" if has_decline_sig else "defer"
                has_explicit = any(
                    x.signal_type == "choice_decline" and len(x.reason.strip()) >= EXPLICIT_REASON_MIN_CHARS
                    for x in items_sorted
                )
            else:
                bucket_disposition = "proceed"
                has_explicit = bool(explicit_reasons)

            bucket = AggregatedBucket(
                key=f"{source}:{category}:{direction}:{topic}",
                source=source,
                category=category,
                direction=direction,
                topic=topic,
                hit_count=hit_count,
                distinct_days=distinct_days,
                decayed_score=decayed,
                latest_ts=latest_ts,
                priority_tier=max_priority,
                disposition=bucket_disposition,
                has_explicit_reason=has_explicit,
                explicit_reasons=explicit_reasons,
                samples=samples,
                evidence_map=evidence_map,
                evidence_seqs=evidence_seqs,
                undistilled_hits=undistilled_hits,
            )

            if category == "auxiliary":
                if distinct_days >= 2 and hit_count >= 3:
                    bucket.promotion_eligible = True
                    auxiliary_signals.append(bucket)
                else:
                    bucket.observing_only = True
                    auxiliary_signals.append(bucket)
                continue

            if category == "thumb":
                # Guardrail 2: single reasonless thumbs-up stays in observing pool; NEVER direct promotion.
                if (distinct_days >= THUMBS_UP_PROMOTE_MIN_DAYS and hit_count >= THUMBS_UP_PROMOTE_MIN_HITS) or bool(explicit_reasons):
                    bucket.promotion_eligible = True
                    promotion_candidates.append(bucket)
                else:
                    bucket.observing_only = True
                    observing_items.append(bucket)
                continue

            # category == "decision"
            if direction == "negative":
                if explicit_reasons:
                    bucket.promotion_eligible = True
                    promotion_candidates.append(bucket)
                elif distinct_days >= DECLINE_PATTERN_MIN_DAYS and hit_count >= DECLINE_PATTERN_MIN_HITS:
                    bucket.promotion_eligible = True
                    bucket.gentle_throttle = True
                    repeated_decline_topics.append(bucket)
                    promotion_candidates.append(bucket)
                else:
                    # Guardrail 3: single (or <3 cross-day) reasonless decline is instance-scoped.
                    bucket.instance_decline = True
                    instance_declines.append(bucket)
            else:
                if distinct_days >= CHOICE_PROCEED_PROMOTE_MIN_DAYS and hit_count >= CHOICE_PROCEED_PROMOTE_MIN_HITS:
                    bucket.promotion_eligible = True
                    promotion_candidates.append(bucket)
                else:
                    bucket.observing_only = True
                    observing_items.append(bucket)

        sort_key = lambda b: (-b.priority_tier, -b.decayed_score, -b.latest_ts)
        promotion_candidates.sort(key=sort_key)
        observing_items.sort(key=sort_key)
        instance_declines.sort(key=sort_key)
        repeated_decline_topics.sort(key=sort_key)
        auxiliary_signals.sort(key=sort_key)

        return AggregationReport(
            now_ts=now_ts,
            since_ts=since_ts,
            through_seq=max_seq,
            total_signals=len(signals),
            undistilled_effective_count=undistilled_effective,
            promotion_candidates=promotion_candidates,
            observing_items=observing_items,
            instance_declines=instance_declines,
            repeated_decline_topics=repeated_decline_topics,
            auxiliary_signals=auxiliary_signals,
        )


# ── 3. Managed Markdown Sync, Tombstone Detection & 45-Day Cold Archival ───────


def _format_managed_bullet(rule_id: str, rule_text: str, source_tag: str) -> str:
    clean_text = _RULE_MARKER_RE.sub("", str(rule_text or "").strip())
    clean_text = _SOURCE_TAG_SUFFIX_RE.sub("", clean_text).strip()
    if clean_text.startswith(("- ", "* ", "• ")):
        clean_text = clean_text[2:].strip()
    clean_tag = str(source_tag or "").strip()[:40]
    suffix = f"（{clean_tag}）" if clean_tag else ""
    return f"- {clean_text}{suffix} <!-- momo-fb:{rule_id} -->"


def _strip_managed_bullet_text(line: str) -> str:
    body = _RULE_MARKER_RE.sub("", line.strip())
    if body.startswith(("- ", "* ", "• ")):
        body = body[2:].strip()
    body = _SOURCE_TAG_SUFFIX_RE.sub("", body).strip()
    return body


def _read_target_markdown(data_dir: Path, target_file: str) -> str | None:
    from momo_memory import MoMoMemory

    mem = MoMoMemory(Path(data_dir))
    fpath = mem.memories_dir / target_file
    if not fpath.is_file():
        return None
    try:
        return fpath.read_text(encoding="utf-8")
    except OSError:
        return None


def _find_managed_block_bounds(lines: list[str], start_marker: str, end_marker: str) -> tuple[int | None, int | None]:
    start_idx = next((i for i, ln in enumerate(lines) if ln.strip() == start_marker), None)
    if start_idx is None:
        return None, None
    end_idx = next((i for i in range(start_idx + 1, len(lines)) if lines[i].strip() == end_marker), None)
    if end_idx is None:
        return None, None
    return start_idx, end_idx


def _ensure_managed_block(
    lines: list[str],
    *,
    heading: str,
    start_marker: str,
    end_marker: str,
    before_heading: str = "",
    adopt_legacy_markers: bool = False,
) -> tuple[list[str], int, int]:
    """Ensure `start_marker` .. `end_marker` exists under `heading`; return `(lines, start_idx, end_idx)`."""
    working = list(lines)
    start_idx, end_idx = _find_managed_block_bounds(working, start_marker, end_marker)
    if start_idx is not None and end_idx is not None:
        return working, start_idx, end_idx

    # Clean stray orphan delimiter lines before recreating a valid pair.
    working = [ln for ln in working if ln.strip() not in (start_marker, end_marker)]

    adopted: list[str] = []
    if adopt_legacy_markers:
        arch_idx = next((i for i, ln in enumerate(working) if ln.strip() == _COLD_ARCHIVE_HEADING), None)
        limit = arch_idx if arch_idx is not None else len(working)
        kept: list[str] = []
        for idx, ln in enumerate(working):
            if idx < limit and _ANY_RULE_MARKER_RE.search(ln):
                adopted.append(ln)
            else:
                kept.append(ln)
        working = kept

    block = [start_marker, *adopted, end_marker]
    h_idx = next((i for i, ln in enumerate(working) if ln.strip() == heading), None)
    if h_idx is not None:
        insert_at = h_idx + 1
        while insert_at < len(working) and not working[insert_at].strip().startswith("## "):
            insert_at += 1
        while insert_at > h_idx + 1 and not working[insert_at - 1].strip():
            insert_at -= 1
        working[insert_at:insert_at] = block
    elif before_heading:
        b_idx = next((i for i, ln in enumerate(working) if ln.strip() == before_heading), None)
        if b_idx is not None:
            insertion = [heading, *block, ""]
            if b_idx > 0 and working[b_idx - 1].strip():
                insertion = [""] + insertion
            working[b_idx:b_idx] = insertion
        else:
            if working and working[-1].strip():
                working.append("")
            working.extend([heading, *block])
    else:
        if working and working[-1].strip():
            working.append("")
        working.extend([heading, *block])

    s_idx, e_idx = _find_managed_block_bounds(working, start_marker, end_marker)
    assert s_idx is not None and e_idx is not None
    return working, s_idx, e_idx


def _upsert_rule_in_markdown(
    data_dir: Path,
    *,
    target_file: str,
    rule_id: str,
    rule_text: str,
    source_tag: str,
    archived: bool = False,
) -> tuple[bool, list[str]]:
    """Atomically upsert a managed preference rule under `.notebooks.lock` via `read_modify_write_notebook`.

    Returns `(success, demoted_rule_ids)` where `demoted_rule_ids` lists older active rule IDs evicted
    from the hot section by `_enforce_hot_section_budget` so callers can sync their DB status to `archived`.
    """
    if target_file not in ALLOWED_TARGET_FILES:
        raise ValueError(f"Unsupported target_file: {target_file}")
    from momo_memory import MoMoMemory

    mem = MoMoMemory(Path(data_dir))
    marker = f"<!-- momo-fb:{rule_id} -->"

    if target_file == "USER.md":
        if archived:
            return _remove_rule_from_markdown(data_dir, target_file="USER.md", rule_id=rule_id, rule_text=rule_text), []
        entry_text = f"{rule_text.strip()} {marker}"
        with mem.store() as store:
            existing_match = next((e for e in store.user_entries if marker in e), None)
            if existing_match is not None:
                res = store.patch("user", existing_match, entry_text)
            else:
                res = store.add("user", entry_text)
            return bool(res.get("success")), []

    bullet = _format_managed_bullet(rule_id, rule_text, source_tag)
    demoted_ids: list[str] = []

    def _transform(existing: str | None) -> str:
        demoted_ids.clear()
        if existing is not None and existing.strip():
            base_text = existing
        elif target_file == "PROACTIVE_PREFERENCES.md":
            from life_pulse import DEFAULT_PROACTIVE_PREFERENCES_MD

            base_text = DEFAULT_PROACTIVE_PREFERENCES_MD
        else:
            base_text = "# MoMo 学习日志\n\n## 学到的偏好\n"

        # Remove any prior occurrence of this rule_id first (supports moving between hot & archive blocks).
        lines = [ln for ln in base_text.splitlines() if marker not in ln]
        if archived:
            lines, _s, end_idx = _ensure_managed_block(
                lines,
                heading=_COLD_ARCHIVE_HEADING,
                start_marker=ARCHIVE_BLOCK_START,
                end_marker=ARCHIVE_BLOCK_END,
            )
            lines.insert(end_idx, bullet)
        else:
            lines, _s, end_idx = _ensure_managed_block(
                lines,
                heading=_MANAGED_HEADING_BY_FILE[target_file],
                start_marker=MANAGED_BLOCK_START,
                end_marker=MANAGED_BLOCK_END,
                before_heading=_COLD_ARCHIVE_HEADING,
                adopt_legacy_markers=True,
            )
            lines.insert(end_idx, bullet)

        new_body = "\n".join(lines).strip()
        if not archived and target_file == "LEARNINGS.md":
            new_body, demoted = _enforce_hot_section_budget(
                new_body,
                max_chars=LEARNINGS_HOT_MAX_CHARS,
                allow_archive=True,
                keep_rule_id=rule_id,
            )
            demoted_ids.extend(demoted)
        elif not archived and target_file == "PROACTIVE_PREFERENCES.md":
            new_body, demoted = _enforce_hot_section_budget(
                new_body,
                max_chars=PROACTIVE_PREFERENCES_HOT_MAX_CHARS,
                allow_archive=False,
                keep_rule_id=rule_id,
            )
            demoted_ids.extend(demoted)
        return new_body

    res = mem.read_modify_write_notebook(target_file, _transform)
    ok = bool(res.get("success"))
    return ok, (list(demoted_ids) if ok else [])


def _enforce_hot_section_budget(
    markdown: str,
    *,
    max_chars: int,
    allow_archive: bool,
    keep_rule_id: str | None = None,
) -> tuple[str, list[str]]:
    """Keep the hot prefix under `max_chars`, demoting oldest managed bullets while keeping block bounds intact.

    When `keep_rule_id` is set, that newly-upserted rule is not immediately evicted by its own write even if
    non-managed prose alone already exceeds `max_chars`. Returns `(updated_markdown, demoted_rule_ids)`.
    """
    lines = markdown.splitlines()
    archive_idx = next((i for i, ln in enumerate(lines) if ln.strip() == _COLD_ARCHIVE_HEADING), None)
    hot_lines = lines[:archive_idx] if archive_idx is not None else list(lines)
    cold_lines = lines[archive_idx:] if archive_idx is not None else []
    demoted: list[str] = []
    demoted_ids: list[str] = []
    keep_id = str(keep_rule_id or "").strip()
    while len("\n".join(hot_lines).strip()) > max_chars:
        managed_idx: int | None = None
        managed_rule_id = ""
        for i, ln in enumerate(hot_lines):
            stripped = ln.strip()
            if stripped in (MANAGED_BLOCK_START, MANAGED_BLOCK_END, ARCHIVE_BLOCK_START, ARCHIVE_BLOCK_END):
                continue
            m = _ANY_RULE_MARKER_RE.search(ln)
            if not m:
                continue
            rid = m.group(1)
            if rid in ("start", "end"):
                continue
            if keep_id and rid == keep_id:
                continue
            managed_idx = i
            managed_rule_id = rid
            break
        if managed_idx is None:
            break
        demoted.append(hot_lines.pop(managed_idx))
        demoted_ids.append(managed_rule_id)
    if demoted and allow_archive:
        cold_lines, _as, a_end = _ensure_managed_block(
            cold_lines,
            heading=_COLD_ARCHIVE_HEADING,
            start_marker=ARCHIVE_BLOCK_START,
            end_marker=ARCHIVE_BLOCK_END,
        )
        for item in demoted:
            cold_lines.insert(a_end, item)
            a_end += 1
    merged = "\n".join(hot_lines).rstrip()
    if cold_lines:
        merged = merged + "\n\n" + "\n".join(cold_lines).lstrip()
    return merged.strip(), demoted_ids


def _archive_demoted_rules(conn: sqlite3.Connection, demoted_ids: list[str], *, now_ts: float) -> int:
    """Sync hot-budget evicted rules to status='archived' in DB without revoking or writing tombstones."""
    clean_ids = [rid for rid in dict.fromkeys(str(x).strip() for x in demoted_ids) if rid]
    if not clean_ids:
        return 0
    placeholders = ",".join("?" for _ in clean_ids)
    with conn:
        cur = conn.execute(
            f"UPDATE feedback_learned_rules SET status='archived', updated_at=? "
            f"WHERE status='active' AND id IN ({placeholders})",
            (now_ts, *clean_ids),
        )
        return int(cur.rowcount or 0)


def _remove_rule_from_markdown(
    data_dir: Path,
    *,
    target_file: str,
    rule_id: str,
    rule_text: str = "",
) -> bool:
    if target_file not in ALLOWED_TARGET_FILES:
        return False
    from momo_memory import MoMoMemory

    mem = MoMoMemory(Path(data_dir))
    marker = f"<!-- momo-fb:{rule_id} -->"
    if target_file == "USER.md":
        with mem.store() as store:
            # Strict marker-only removal on USER.md so hand-written user entries are never touched.
            match = next((e for e in store.user_entries if marker in e), None)
            if match is None:
                return False
            res = store.remove("user", match)
            return bool(res.get("success"))

    fp = _rule_text_fingerprint(rule_text) if rule_text else ""
    removed_flag = False

    def _transform(existing: str | None) -> str | None:
        nonlocal removed_flag
        if existing is None:
            return None
        old_lines = existing.splitlines()
        new_lines: list[str] = []
        in_managed = False
        in_archive = False
        for ln in old_lines:
            stripped = ln.strip()
            if stripped == MANAGED_BLOCK_START:
                in_managed = True
                new_lines.append(ln)
                continue
            if stripped == MANAGED_BLOCK_END:
                in_managed = False
                new_lines.append(ln)
                continue
            if stripped == ARCHIVE_BLOCK_START:
                in_archive = True
                new_lines.append(ln)
                continue
            if stripped == ARCHIVE_BLOCK_END:
                in_archive = False
                new_lines.append(ln)
                continue
            if marker in ln:
                removed_flag = True
                continue
            # Fingerprint fallback is strictly scoped inside managed blocks so hand-written user bullets are never touched.
            if (
                (in_managed or in_archive)
                and fp
                and stripped.startswith(("- ", "* ", "• "))
                and _rule_text_fingerprint(ln) == fp
            ):
                removed_flag = True
                continue
            new_lines.append(ln)
        if not removed_flag:
            return None
        new_body = "\n".join(new_lines).strip()
        return new_body or f"# {Path(target_file).stem}"

    res = mem.read_modify_write_notebook(target_file, _transform)
    return bool(res.get("success")) and removed_flag


def sync_user_markdown_deletions(data_dir: Path, *, now_ts: float | None = None) -> dict[str, int]:
    """Detect user manual deletions/edits strictly when file is readable and managed block bounds remain intact."""
    ts = float(time.time() if now_ts is None else now_ts)
    conn = _open_conversation_db(Path(data_dir), readonly=False)
    if conn is None:
        return {"revoked": 0, "edited": 0, "archived": 0}
    revoked_count = 0
    edited_count = 0
    archived_count = 0
    with closing(conn):
        active_rows = conn.execute(
            "SELECT * FROM feedback_learned_rules WHERE status='active'"
        ).fetchall()
        if not active_rows:
            return {"revoked": 0, "edited": 0, "archived": 0}
        active_user_ids = {row["id"] for row in active_rows if row["target_file"] == "USER.md"}
        cache: dict[str, str | None] = {}
        user_markers_cache: set[str] | None = None
        for row in active_rows:
            tfile = row["target_file"]
            if tfile not in cache:
                cache[tfile] = _read_target_markdown(Path(data_dir), tfile)
            content = cache[tfile]
            rule_id = row["id"]
            marker = f"<!-- momo-fb:{rule_id} -->"
            # Missing file or OSError -> NEVER bulk-revoke or write false tombstones.
            if content is None:
                continue

            if tfile == "USER.md":
                if not content.strip():
                    continue
                matched_line = next((ln for ln in content.splitlines() if marker in ln), None)
                if matched_line is not None:
                    live_text = _strip_managed_bullet_text(matched_line)
                    if live_text and _rule_text_fingerprint(live_text) != _rule_text_fingerprint(row["rule_text"]):
                        new_sig = rule_signature(tfile, live_text)
                        conflict = conn.execute(
                            "SELECT 1 FROM feedback_learned_rules WHERE signature=? AND id != ?",
                            (new_sig, rule_id),
                        ).fetchone()
                        if conflict is None:
                            with conn:
                                conn.execute(
                                    """UPDATE feedback_learned_rules
                                       SET rule_text=?, signature=?, user_edited=1, source_priority=?,
                                           source_tag='已编辑', updated_at=?
                                       WHERE id=?""",
                                    (live_text[:400], new_sig, RULE_PRIORITY["user_edited"], ts, rule_id),
                                )
                            edited_count += 1
                    continue
                # m-2: USER.md has no managed block delimiters. Only tombstone when other managed momo-fb
                # markers remain present AND only this active rule's marker disappeared (prevents Dream
                # update_core_memory rewrites from falsely tombstoning managed USER.md rules).
                if user_markers_cache is None:
                    user_markers_cache = {
                        m.group(1)
                        for m in _ANY_RULE_MARKER_RE.finditer(content)
                        if m.group(1) not in ("start", "end")
                    }
                other_markers_present = bool(user_markers_cache - {rule_id})
                missing_active_user_ids = active_user_ids - user_markers_cache
                if not other_markers_present or missing_active_user_ids != {rule_id}:
                    continue
                expected_fp = _rule_text_fingerprint(row["rule_text"])
                still_present = bool(
                    expected_fp
                    and any(expected_fp in _rule_text_fingerprint(ln) for ln in content.splitlines() if ln.strip())
                )
                if not still_present:
                    with conn:
                        conn.execute(
                            "UPDATE feedback_learned_rules SET status='revoked', updated_at=? WHERE id=?",
                            (ts, rule_id),
                        )
                        conn.execute(
                            """INSERT INTO feedback_revoked_rules(signature, rule_text, target_file, revoked_at)
                               VALUES(?,?,?,?)
                               ON CONFLICT(signature) DO UPDATE SET revoked_at=excluded.revoked_at""",
                            (row["signature"], row["rule_text"], tfile, ts),
                        )
                    revoked_count += 1
                continue

            lines = content.splitlines()
            start_idx, end_idx = _find_managed_block_bounds(lines, MANAGED_BLOCK_START, MANAGED_BLOCK_END)
            arch_start, arch_end = _find_managed_block_bounds(lines, ARCHIVE_BLOCK_START, ARCHIVE_BLOCK_END)
            if arch_start is not None and arch_end is not None:
                archive_lines = lines[arch_start + 1 : arch_end]
            else:
                cold_idx = next((i for i, ln in enumerate(lines) if ln.strip() == _COLD_ARCHIVE_HEADING), None)
                archive_lines = lines[cold_idx + 1 :] if cold_idx is not None else []

            if start_idx is not None and end_idx is not None:
                managed_lines = lines[start_idx + 1 : end_idx]
                matched_line = next((ln for ln in managed_lines if marker in ln), None)
                if matched_line is not None:
                    live_text = _strip_managed_bullet_text(matched_line)
                    if live_text and _rule_text_fingerprint(live_text) != _rule_text_fingerprint(row["rule_text"]):
                        new_sig = rule_signature(tfile, live_text)
                        conflict = conn.execute(
                            "SELECT 1 FROM feedback_learned_rules WHERE signature=? AND id != ?",
                            (new_sig, rule_id),
                        ).fetchone()
                        if conflict is None:
                            with conn:
                                conn.execute(
                                    """UPDATE feedback_learned_rules
                                       SET rule_text=?, signature=?, user_edited=1, source_priority=?,
                                           source_tag='已编辑', updated_at=?
                                       WHERE id=?""",
                                    (live_text[:400], new_sig, RULE_PRIORITY["user_edited"], ts, rule_id),
                                )
                            edited_count += 1
                    continue
            else:
                managed_lines = []

            # R2-P1-2: If the marker moved into the cold archive block (e.g. hot-budget demotion),
            # sync DB status to 'archived' — NEVER revoke and NEVER write a tombstone.
            if any(marker in ln for ln in archive_lines):
                with conn:
                    conn.execute(
                        "UPDATE feedback_learned_rules SET status='archived', updated_at=? WHERE id=?",
                        (ts, rule_id),
                    )
                archived_count += 1
                continue

            # Only inspect deletions when managed block boundaries are intact (never bulk-revoke if block missing).
            if start_idx is None or end_idx is None:
                continue

            # Rule marker disappeared from an intact managed block: check whether plain text still exists in block.
            expected_fp = _rule_text_fingerprint(row["rule_text"])
            still_present = bool(
                expected_fp
                and any(expected_fp in _rule_text_fingerprint(ln) for ln in managed_lines if ln.strip())
            )
            if not still_present:
                with conn:
                    conn.execute(
                        "UPDATE feedback_learned_rules SET status='revoked', updated_at=? WHERE id=?",
                        (ts, rule_id),
                    )
                    conn.execute(
                        """INSERT INTO feedback_revoked_rules(signature, rule_text, target_file, revoked_at)
                           VALUES(?,?,?,?)
                           ON CONFLICT(signature) DO UPDATE SET revoked_at=excluded.revoked_at""",
                        (row["signature"], row["rule_text"], tfile, ts),
                    )
                revoked_count += 1
    return {"revoked": revoked_count, "edited": edited_count, "archived": archived_count}


def run_idle_maintenance(data_dir: str | Path, *, now_ts: float | None = None) -> dict[str, int]:
    """Low-frequency idle maintenance for manual Markdown sync and 45-day stale archival (never called on GET)."""
    base = Path(data_dir)
    if not (base / "runtime" / "conversation.sqlite").is_file():
        return {"revoked": 0, "edited": 0, "archived": 0}
    ts = float(time.time() if now_ts is None else now_ts)
    sync_res = sync_user_markdown_deletions(base, now_ts=ts)
    archived = sync_res["archived"] + archive_stale_rules(base, now_ts=ts)
    return {"revoked": sync_res["revoked"], "edited": sync_res["edited"], "archived": archived}


def archive_stale_rules(
    data_dir: Path,
    *,
    now_ts: float | None = None,
    archive_after_days: float = COLD_ARCHIVE_DAYS,
) -> int:
    """Move unedited active rules without fresh evidence for >45 days to archived/cold storage."""
    ts = float(time.time() if now_ts is None else now_ts)
    cutoff = ts - float(archive_after_days) * 86400.0
    conn = _open_conversation_db(Path(data_dir), readonly=False)
    if conn is None:
        return 0
    archived = 0
    with closing(conn):
        stale = conn.execute(
            """SELECT * FROM feedback_learned_rules
               WHERE status='active' AND user_edited=0 AND last_evidenced_at < ?""",
            (cutoff,),
        ).fetchall()
        for row in stale:
            tfile = row["target_file"]
            if tfile == "LEARNINGS.md":
                _upsert_rule_in_markdown(
                    Path(data_dir),
                    target_file=tfile,
                    rule_id=row["id"],
                    rule_text=row["rule_text"],
                    source_tag=row["source_tag"],
                    archived=True,
                )
            else:
                _remove_rule_from_markdown(
                    Path(data_dir),
                    target_file=tfile,
                    rule_id=row["id"],
                    rule_text=row["rule_text"],
                )
            with conn:
                conn.execute(
                    "UPDATE feedback_learned_rules SET status='archived', updated_at=? WHERE id=?",
                    (ts, row["id"]),
                )
            archived += 1
    return archived


# ── 4. Dual-Mode Consolidator (Dream Synergy + Independent Idle Distillation) ─


def _load_revoked_and_active(
    conn: sqlite3.Connection,
) -> tuple[set[str], set[str], list[dict[str, Any]], list[dict[str, Any]]]:
    revoked_rows = [
        dict(r)
        for r in conn.execute("SELECT signature, rule_text, target_file, revoked_at FROM feedback_revoked_rules").fetchall()
    ]
    revoked_sigs = {r["signature"] for r in revoked_rows}
    revoked_fps: set[str] = set()
    for r in revoked_rows:
        revoked_sigs.add(rule_signature(r["target_file"], r["rule_text"]))
        fp = _rule_text_fingerprint(r["rule_text"])
        if fp:
            revoked_fps.add(fp)
    active_rows = [
        dict(r)
        for r in conn.execute(
            "SELECT * FROM feedback_learned_rules WHERE status IN ('active', 'observing') ORDER BY updated_at DESC"
        ).fetchall()
    ]
    return revoked_sigs, revoked_fps, revoked_rows, active_rows


def _matches_revoked_rule(
    target_file: str,
    candidate_text: str,
    revoked_sigs: set[str],
    revoked_fps: set[str],
) -> bool:
    if rule_signature(target_file, candidate_text) in revoked_sigs:
        return True
    fp = _rule_text_fingerprint(candidate_text)
    return bool(fp and fp in revoked_fps)


def _bucket_source_priority(bucket: AggregatedBucket) -> int:
    if bucket.category == "decision" and bucket.disposition == "decline" and bucket.has_explicit_reason:
        return RULE_PRIORITY["explicit_reason"]
    if bucket.category == "decision":
        return RULE_PRIORITY["repeated_decision"]
    if bucket.category == "thumb":
        return RULE_PRIORITY["repeated_thumb"]
    return RULE_PRIORITY["implicit"]


def build_dream_feedback_digest(
    data_dir: str | Path,
    now_ts: float | None = None,
    *,
    registry: FeedbackSignalRegistry | None = None,
    lookback_days: int = LOOKBACK_DAYS_DEFAULT,
) -> dict[str, Any] | None:
    """Build a pure read-only, bounded feedback digest for Dream final_synthesis_context."""
    base = Path(data_dir)
    if not (base / "runtime" / "conversation.sqlite").is_file():
        return None
    ts = float(time.time() if now_ts is None else now_ts)
    since_ts = ts - max(1, int(lookback_days)) * 86400.0

    conn = _open_conversation_db(base, readonly=True)
    if conn is None:
        return None
    with closing(conn):
        if not _table_exists(conn, "chat_feedback_events"):
            return None
        revoked_sigs, _revoked_fps, revoked_rows, active_rows = _load_revoked_and_active(conn)

    reg = registry or DEFAULT_SIGNAL_REGISTRY
    signals = reg.collect_all(base, since_ts=since_ts, now_ts=ts)
    report = FeedbackAggregator().aggregate(
        signals,
        now_ts=ts,
        since_ts=since_ts,
        revoked_signatures=revoked_sigs,
    )
    if (
        report.total_signals == 0
        and not active_rows
        and not revoked_rows
    ):
        return None
    return report.to_digest(revoked_rules=revoked_rows, active_rules=active_rows)


def mark_feedback_distilled(
    data_dir: str | Path,
    *,
    through_seq: int | None = None,
    run_id: str | None = None,
    status: str = "done",
    summary: dict[str, Any] | None = None,
    now_ts: float | None = None,
) -> int:
    """Advance chat_feedback_events.distilled_at up to through_seq and record a distill run."""
    base = Path(data_dir)
    if not (base / "runtime" / "conversation.sqlite").is_file():
        return 0
    ts = float(time.time() if now_ts is None else now_ts)
    conn = _open_conversation_db(base, readonly=False)
    if conn is None:
        return 0
    with closing(conn):
        if through_seq is None:
            row = conn.execute(
                "SELECT COALESCE(MAX(seq), 0) FROM chat_feedback_events WHERE distilled_at IS NULL"
            ).fetchone()
            target_seq = int(row[0] or 0) if row else 0
        else:
            target_seq = int(through_seq)
        if target_seq <= 0:
            return 0
        with conn:
            updated = conn.execute(
                "UPDATE chat_feedback_events SET distilled_at=? WHERE distilled_at IS NULL AND seq <= ?",
                (ts, target_seq),
            ).rowcount
            rid = str(run_id or f"distill-{uuid.uuid4().hex[:12]}")
            conn.execute(
                """INSERT OR REPLACE INTO feedback_distill_runs(id, through_seq, event_count, status, summary_json, created_at)
                   VALUES(?,?,?,?,?,?)""",
                (
                    rid,
                    target_seq,
                    int(updated),
                    str(status or "done"),
                    json.dumps(summary or {}, ensure_ascii=False, separators=(",", ":")),
                    ts,
                ),
            )
        return int(updated)


def _extract_json_object(raw_text: str) -> dict[str, Any]:
    """Strictly parse a standalone top-level JSON object (or single fenced JSON block); reject prose embeds."""
    text = str(raw_text or "").strip()
    if not text:
        raise ValueError("Empty consolidation output")
    fenced = _FENCED_JSON_ONLY_RE.fullmatch(text)
    if fenced is not None:
        candidate = fenced.group(1).strip()
        if "```" in candidate:
            raise ValueError("Multiple code fences are not accepted in consolidation output")
        text = candidate
    try:
        parsed = json.loads(text)
    except json.JSONDecodeError as exc:
        raise ValueError("Consolidation output must be a standalone top-level JSON object") from exc
    if not isinstance(parsed, dict):
        raise ValueError("Consolidation output must be a JSON object")
    return parsed


def _validate_consolidation_payload(data: Any) -> list[dict[str, Any]]:
    if not isinstance(data, dict):
        raise ValueError("Consolidation output must be a JSON object")
    ops = data.get("operations")
    if not isinstance(ops, list):
        raise ValueError("Consolidation output missing operations list")
    valid_ops = {"add_proposal", "add_observing", "strengthen_rule", "weaken_rule", "supersede_rule"}
    cleaned: list[dict[str, Any]] = []
    for item in ops[:16]:
        if not isinstance(item, dict):
            continue
        op = str(item.get("op") or "").strip()
        if op not in valid_ops:
            continue
        cleaned.append(item)
    return cleaned


class FeedbackConsolidator:
    """Backend-agnostic periodic preference consolidator with host-enforced guardrails."""

    def __init__(
        self,
        *,
        registry: FeedbackSignalRegistry | None = None,
        aggregator: FeedbackAggregator | None = None,
    ) -> None:
        self.registry = registry or DEFAULT_SIGNAL_REGISTRY
        self.aggregator = aggregator or FeedbackAggregator()

    def should_run(self, data_dir: str | Path, *, now_ts: float | None = None) -> bool:
        base = Path(data_dir)
        ts = float(time.time() if now_ts is None else now_ts)
        if not (base / "runtime" / "conversation.sqlite").is_file():
            return False

        import memory_review

        if not memory_review.chat_idle(base, ts):
            return False

        _ensure_runtime_path()
        from provider_notice import background_provider_hold

        if background_provider_hold(base, None, ts):
            return False

        conn = _open_conversation_db(base, readonly=True)
        if conn is None:
            return False
        with closing(conn):
            if not _table_exists(conn, "chat_feedback_events"):
                return False
            # Fast indexed check via partial index chat_feedback_events_undistilled.
            undistilled_raw = conn.execute(
                "SELECT COUNT(*) FROM chat_feedback_events WHERE distilled_at IS NULL"
            ).fetchone()[0]
            if not undistilled_raw:
                return False

            # Daily LLM consolidation budget cap (AGY §6c anti-loop guardrail).
            if _table_exists(conn, "feedback_distill_runs"):
                day_runs = conn.execute(
                    """SELECT COUNT(*) FROM feedback_distill_runs
                       WHERE created_at >= ?
                         AND (status IN ('done', 'failed', 'poisoned')
                              OR COALESCE(json_extract(summary_json, '$.llm_invoked'), 0) = 1)""",
                    (ts - 86400.0,),
                ).fetchone()[0]
                if int(day_runs or 0) >= CONSOLIDATE_DAILY_MAX_RUNS:
                    return False

                recent_runs = conn.execute(
                    "SELECT status, through_seq, created_at FROM feedback_distill_runs ORDER BY created_at DESC LIMIT 10"
                ).fetchall()
                consecutive_failures = 0
                for run_row in recent_runs:
                    if str(run_row["status"] or "") == "failed":
                        consecutive_failures += 1
                    else:
                        break
                if consecutive_failures > 0:
                    last_fail_at = float(recent_runs[0]["created_at"] or 0.0)
                    backoff_idx = min(consecutive_failures - 1, len(CONSOLIDATE_FAILURE_BACKOFFS) - 1)
                    if (ts - last_fail_at) < CONSOLIDATE_FAILURE_BACKOFFS[backoff_idx]:
                        return False
                last_at = float(recent_runs[0]["created_at"] or 0.0) if recent_runs else 0.0
            else:
                last_at = 0.0

        since_ts = ts - LOOKBACK_DAYS_DEFAULT * 86400.0
        chat_signals = ChatFeedbackSource().collect(base, since_ts=since_ts, now_ts=ts)
        effective_undistilled = sum(1 for s in chat_signals if s.undistilled)
        if effective_undistilled >= IDLE_CONSOLIDATE_MIN_EVENTS:
            return True
        if effective_undistilled >= 1 and (ts - last_at) >= IDLE_CONSOLIDATE_MAX_AGE_SECONDS:
            return True
        return False

    @staticmethod
    def _refresh_active_rule_evidence_timestamps(
        conn: sqlite3.Connection,
        report: AggregationReport,
    ) -> int:
        """Refresh `last_evidenced_at` when fresh signals support an active rule's topic so ongoing rules never expire."""
        buckets_by_topic: dict[str, list[AggregatedBucket]] = defaultdict(list)
        for b in report.all_buckets_by_key().values():
            if b.topic and b.undistilled_hits > 0:
                buckets_by_topic[b.topic].append(b)
        if not buckets_by_topic:
            return 0
        refreshed = 0
        rows = conn.execute(
            "SELECT id, bucket_topic, last_evidenced_at FROM feedback_learned_rules WHERE status='active' AND bucket_topic != ''"
        ).fetchall()
        with conn:
            for row in rows:
                matched = buckets_by_topic.get(str(row["bucket_topic"]))
                if not matched:
                    continue
                newest = max(b.latest_ts for b in matched)
                if newest > float(row["last_evidenced_at"] or 0.0):
                    conn.execute(
                        "UPDATE feedback_learned_rules SET last_evidenced_at=? WHERE id=?",
                        (newest, row["id"]),
                    )
                    refreshed += 1
        return refreshed

    def consolidate(
        self,
        data_dir: str | Path,
        *,
        now_ts: float | None = None,
        force: bool = False,
        oneshot_runner: Any = None,
        stop: threading.Event | None = None,
    ) -> dict[str, Any]:
        base = Path(data_dir)
        ts = float(time.time() if now_ts is None else now_ts)
        if not (base / "runtime" / "conversation.sqlite").is_file():
            return {"status": "no_change", "reason": "no_conversation_db"}
        if stop is not None and stop.is_set():
            return {"status": "cancelled", "reason": "stopped"}

        _ensure_runtime_path()
        if oneshot_runner is None:
            from provider_notice import background_provider_hold

            if background_provider_hold(base, None, ts):
                return {"status": "skipped", "reason": "provider_hold"}

        sync_user_markdown_deletions(base, now_ts=ts)
        archived_count = archive_stale_rules(base, now_ts=ts)

        conn = _open_conversation_db(base, readonly=False)
        assert conn is not None
        with closing(conn):
            revoked_sigs, revoked_fps, revoked_rows, active_rows = _load_revoked_and_active(conn)
            max_undistilled_row = conn.execute(
                "SELECT COALESCE(MAX(seq), 0) AS mseq, COUNT(*) AS cnt FROM chat_feedback_events WHERE distilled_at IS NULL"
            ).fetchone()
            max_undistilled_seq = int(max_undistilled_row["mseq"] or 0)
            raw_undistilled_cnt = int(max_undistilled_row["cnt"] or 0)

        since_ts = ts - LOOKBACK_DAYS_DEFAULT * 86400.0
        signals = self.registry.collect_all(base, since_ts=since_ts, now_ts=ts)
        report = self.aggregator.aggregate(
            signals,
            now_ts=ts,
            since_ts=since_ts,
            revoked_signatures=revoked_sigs,
        )

        # Refresh active rule evidence timestamps deterministically from fresh supporting signals.
        ev_conn = _open_conversation_db(base, readonly=False)
        if ev_conn is not None:
            with closing(ev_conn):
                self._refresh_active_rule_evidence_timestamps(ev_conn, report)

        if report.undistilled_effective_count == 0 and not force:
            # Advance cancelled-only events so they don't accumulate forever.
            if raw_undistilled_cnt > 0 and max_undistilled_seq > 0:
                mark_feedback_distilled(
                    base,
                    through_seq=max_undistilled_seq,
                    status="no_change",
                    summary={"cancelled_only": raw_undistilled_cnt, "archived": archived_count, "llm_invoked": False},
                    now_ts=ts,
                )
            return {
                "status": "no_change",
                "archived": archived_count,
                "proposals_added": 0,
                "rules_updated": 0,
            }

        if stop is not None and stop.is_set():
            return {"status": "cancelled", "reason": "stopped"}

        digest = report.to_digest(revoked_rules=revoked_rows, active_rules=active_rows)
        runner = oneshot_runner
        if runner is None:
            from backends.registry import AutoBackend

            runner = AutoBackend.from_config(base).oneshot_runner(base)

        from backends.protocols import OneshotRequest

        system_prompt = (
            "你是 MoMo Agent 的个人偏好离线整理器。根据结构化用户反馈统计，产出极简、克制、非冗余的偏好维护操作 JSON。\n"
            "严格遵守以下硬规则：\n"
            "1. 仅输出一个完整顶层合法 JSON 对象（不要在 JSON 外夹杂自然语言解释），顶层字段为 `operations`（数组）。\n"
            "2. 每条操作必须填写 `bucket_key`，且必须精确引用摘要中对应桶的 `key` 字段。\n"
            "3. 单次无理由赞成（`observing_items`）只能产出 `add_observing`，绝不产出 `add_proposal`。\n"
            "4. 单次无理由不推进（`instance_declines`）绝不产出规则；仅当 `repeated_decline_topics`（跨多日 ≥3 次）或带明确 `explicit_reasons` 时才可提炼柔和降频/门槛规则。\n"
            "5. 绝不复活 `revoked_rules` 中的任何规则；绝不削弱或覆盖 `user_edited=true` 或更高优先级的规则。\n"
            "6. 优先 `strengthen_rule` / `supersede_rule` 合并重写已有规则，避免无限追加；每条 `rule_text` 控制在 15–60 字清晰自然中文。"
        )
        user_prompt = (
            "以下是近期已去重、经时间衰减与跨日门控统计后的反馈摘要（JSON）：\n"
            + json.dumps(digest, ensure_ascii=False, separators=(",", ":"))
            + "\n\n请严格按 JSON Schema 返回 `{\"operations\": [...]}`。若无需变更，返回 `{\"operations\": []}`。"
        )
        req = OneshotRequest(
            prompt=user_prompt,
            system_prompt=system_prompt,
            instructions=system_prompt,
            max_tokens=2048,
            timeout_seconds=90.0,
            json_schema=CONSOLIDATION_JSON_SCHEMA,
            stop=stop,
        )
        try:
            resp = runner.complete(req)
            parsed = resp.structured if isinstance(resp.structured, dict) else _extract_json_object(resp.text)
            operations = _validate_consolidation_payload(parsed)
        except Exception as exc:
            if stop is not None and stop.is_set():
                return {"status": "cancelled", "reason": "stopped"}
            log.warning("FeedbackConsolidator oneshot failed: %s", type(exc).__name__)
            fail_conn = _open_conversation_db(base, readonly=False)
            same_batch_fails = 1
            if fail_conn is not None:
                with closing(fail_conn):
                    recent = fail_conn.execute(
                        "SELECT status, through_seq FROM feedback_distill_runs ORDER BY created_at DESC LIMIT 10"
                    ).fetchall()
                    prior_same = 0
                    for r in recent:
                        if str(r["status"] or "") == "failed" and int(r["through_seq"] or 0) == max_undistilled_seq:
                            prior_same += 1
                        else:
                            break
                    same_batch_fails = prior_same + 1

            if same_batch_fails >= CONSOLIDATE_POISON_THRESHOLD and max_undistilled_seq > 0:
                mark_feedback_distilled(
                    base,
                    through_seq=max_undistilled_seq,
                    run_id=f"idle-poison-{uuid.uuid4().hex[:10]}",
                    status="poisoned",
                    summary={
                        "error_type": type(exc).__name__,
                        "consecutive_failures": same_batch_fails,
                        "llm_invoked": True,
                    },
                    now_ts=ts,
                )
                return {
                    "status": "poisoned",
                    "error_type": type(exc).__name__,
                    "through_seq": max_undistilled_seq,
                    "consecutive_failures": same_batch_fails,
                }

            run_id = f"idle-fail-{uuid.uuid4().hex[:10]}"
            fail_conn2 = _open_conversation_db(base, readonly=False)
            if fail_conn2 is not None:
                with closing(fail_conn2), fail_conn2:
                    fail_conn2.execute(
                        """INSERT OR REPLACE INTO feedback_distill_runs(id, through_seq, event_count, status, summary_json, created_at)
                           VALUES(?,?,?,?,?,?)""",
                        (
                            run_id,
                            max_undistilled_seq,
                            0,
                            "failed",
                            json.dumps(
                                {
                                    "error_type": type(exc).__name__,
                                    "consecutive_failures": same_batch_fails,
                                    "llm_invoked": True,
                                },
                                separators=(",", ":"),
                            ),
                            ts,
                        ),
                    )
            return {
                "status": "failed",
                "error_type": type(exc).__name__,
                "consecutive_failures": same_batch_fails,
            }

        if stop is not None and stop.is_set():
            return {"status": "cancelled", "reason": "stopped"}

        applied = self._apply_operations(
            base,
            operations=operations,
            report=report,
            revoked_sigs=revoked_sigs,
            revoked_fps=revoked_fps,
            now_ts=ts,
        )
        through_seq = max(max_undistilled_seq, report.through_seq)
        summary = {**applied, "archived": archived_count, "llm_invoked": True}
        if through_seq > 0:
            mark_feedback_distilled(
                base,
                through_seq=through_seq,
                run_id=f"idle-{uuid.uuid4().hex[:10]}",
                status="done" if (applied["proposals_added"] or applied["rules_updated"] or applied["observing_added"]) else "no_change",
                summary=summary,
                now_ts=ts,
            )
        return {"status": "done", **summary}

    def _apply_operations(
        self,
        data_dir: Path,
        *,
        operations: list[dict[str, Any]],
        report: AggregationReport,
        revoked_sigs: set[str],
        revoked_fps: set[str] | None = None,
        now_ts: float,
    ) -> dict[str, int]:
        buckets_by_key = report.all_buckets_by_key()
        rev_fps = revoked_fps if revoked_fps is not None else set()
        stats = {
            "proposals_added": 0,
            "observing_added": 0,
            "rules_updated": 0,
            "skipped_guardrail": 0,
        }
        conn = _open_conversation_db(data_dir, readonly=False)
        assert conn is not None
        with closing(conn):
            for item in operations:
                try:
                    self._apply_single_operation(
                        conn,
                        data_dir,
                        item=item,
                        buckets_by_key=buckets_by_key,
                        revoked_sigs=revoked_sigs,
                        revoked_fps=rev_fps,
                        now_ts=now_ts,
                        stats=stats,
                    )
                except Exception as exc:
                    log.warning("FeedbackConsolidator skipped malformed op: %s", type(exc).__name__)
                    stats["skipped_guardrail"] += 1
        return stats

    def _apply_single_operation(
        self,
        conn: sqlite3.Connection,
        data_dir: Path,
        *,
        item: dict[str, Any],
        buckets_by_key: dict[str, AggregatedBucket],
        revoked_sigs: set[str],
        revoked_fps: set[str],
        now_ts: float,
        stats: dict[str, int],
    ) -> None:
        op = str(item.get("op") or "").strip()
        bucket_key = str(item.get("bucket_key") or "").strip()
        bucket = buckets_by_key.get(bucket_key)
        if bucket is None:
            stats["skipped_guardrail"] += 1
            return

        # Optional op-level topic claim must stay scoped to the cited bucket's topic.
        claimed_topic = str(item.get("topic") or "").strip()
        if claimed_topic and claimed_topic != bucket.topic:
            stats["skipped_guardrail"] += 1
            return

        op_priority = _bucket_source_priority(bucket)

        if op == "add_proposal":
            rule_text = _redact_grant_tokens(str(item.get("rule_text") or "").strip())[:360]
            target_file = str(item.get("target_file") or "LEARNINGS.md").strip()
            category = str(item.get("category") or "").strip().lower()
            if not category:
                category = "decision" if bucket.category == "decision" else "thumb"
            source_tag = str(item.get("source_tag") or "来自近期反馈").strip()[:48]
            evidence_quote = _redact_grant_tokens(str(item.get("evidence_quote") or "").strip())[:300]
            if not rule_text or target_file not in ALLOWED_TARGET_FILES or category not in ("decision", "thumb"):
                stats["skipped_guardrail"] += 1
                return
            # Category cannot escalate across bucket types (e.g., thumb bucket cannot pose as decision).
            if bucket.category == "thumb" and category != "thumb":
                stats["skipped_guardrail"] += 1
                return
            if bucket.category == "decision" and category != "decision":
                stats["skipped_guardrail"] += 1
                return
            sig = rule_signature(target_file, rule_text)
            # Guardrail 5: tombstone blocks resurrection across signature & normalized rule text.
            if _matches_revoked_rule(target_file, rule_text, revoked_sigs, revoked_fps):
                stats["skipped_guardrail"] += 1
                return
            # Guardrail 3: single reasonless instance_decline can NEVER produce a proposal or active rule.
            if bucket.instance_decline:
                stats["skipped_guardrail"] += 1
                return
            # Guardrail 2: per-bucket promotion gate; ineligible observing buckets downgrade strictly to observing.
            if not bucket.promotion_eligible:
                if bucket.observing_only:
                    self._upsert_observing_rule(
                        conn,
                        sig=sig,
                        rule_text=rule_text,
                        target_file=target_file,
                        source_tag=source_tag,
                        evidence_quote=evidence_quote,
                        evidence_map=bucket.evidence_map,
                        source_priority=op_priority,
                        bucket_topic=bucket.topic,
                        now_ts=now_ts,
                    )
                    stats["observing_added"] += 1
                else:
                    stats["skipped_guardrail"] += 1
                return

            # Host hard guardrail: ONLY decline buckets with a host-verified explicit reason may bypass
            # pending approval into active Markdown; ALL other promotion-eligible patterns (thumbs-up,
            # repeated proceed, repeated reasonless declines, auxiliary) MUST go to pending proposals.
            is_explicit_direct = (
                bucket.category == "decision"
                and bucket.disposition == "decline"
                and bucket.has_explicit_reason
            )
            if is_explicit_direct:
                rule_id = self._upsert_active_rule(
                    conn,
                    data_dir,
                    sig=sig,
                    rule_text=rule_text,
                    target_file=target_file,
                    category="decision",
                    source_tag=source_tag,
                    evidence_quote=evidence_quote,
                    evidence_map=bucket.evidence_map,
                    source_priority=op_priority,
                    bucket_topic=bucket.topic,
                    now_ts=now_ts,
                )
                if rule_id:
                    stats["rules_updated"] += 1
                else:
                    stats["skipped_guardrail"] += 1
            else:
                if self._insert_pending_proposal(
                    conn,
                    sig=sig,
                    rule_text=rule_text,
                    target_file=target_file,
                    category=category,
                    source_tag=source_tag,
                    evidence_quote=evidence_quote,
                    evidence_map=bucket.evidence_map,
                    source_priority=op_priority,
                    bucket_topic=bucket.topic,
                    now_ts=now_ts,
                ):
                    stats["proposals_added"] += 1

        elif op == "add_observing":
            if bucket.instance_decline:
                stats["skipped_guardrail"] += 1
                return
            rule_text = _redact_grant_tokens(str(item.get("rule_text") or "").strip())[:360]
            target_file = str(item.get("target_file") or "LEARNINGS.md").strip()
            source_tag = str(item.get("source_tag") or "观察中").strip()[:48]
            evidence_quote = _redact_grant_tokens(str(item.get("evidence_quote") or "").strip())[:300]
            if not rule_text or target_file not in ALLOWED_TARGET_FILES:
                stats["skipped_guardrail"] += 1
                return
            sig = rule_signature(target_file, rule_text)
            if _matches_revoked_rule(target_file, rule_text, revoked_sigs, revoked_fps):
                stats["skipped_guardrail"] += 1
                return
            self._upsert_observing_rule(
                conn,
                sig=sig,
                rule_text=rule_text,
                target_file=target_file,
                source_tag=source_tag,
                evidence_quote=evidence_quote,
                evidence_map=bucket.evidence_map,
                source_priority=op_priority,
                bucket_topic=bucket.topic,
                now_ts=now_ts,
            )
            stats["observing_added"] += 1

        elif op == "strengthen_rule":
            # Host hard guardrail: strengthen_rule strictly requires a promotion-eligible bucket.
            if not bucket.promotion_eligible:
                stats["skipped_guardrail"] += 1
                return
            rid = str(item.get("rule_id") or "").strip()
            row = conn.execute("SELECT * FROM feedback_learned_rules WHERE id=?", (rid,)).fetchone()
            if row is None or row["status"] == "revoked":
                stats["skipped_guardrail"] += 1
                return
            existing_map = _parse_evidence_map(row["evidence_seqs_json"])
            merged_map, new_hits, new_days, added_count = _merge_evidence(
                existing_map,
                bucket.evidence_map,
                existing_hits=_safe_int(row["hit_count"], 1, min_val=1),
                existing_days=_safe_int(row["distinct_days"], 1, min_val=1),
            )
            existing_prio = _safe_int(row["source_priority"], RULE_PRIORITY["implicit"])
            new_prio = max(existing_prio, op_priority)
            new_topic = str(row["bucket_topic"] or bucket.topic)
            new_quote = _redact_grant_tokens(str(item.get("evidence_quote") or row["evidence_quote"]).strip())[:300]
            new_tag = (
                row["source_tag"]
                if int(row["user_edited"]) == 1
                else str(item.get("source_tag") or row["source_tag"]).strip()[:48]
            )
            new_evidenced_at = max(float(row["last_evidenced_at"] or 0.0), bucket.latest_ts)
            if added_count > 0 or not existing_map:
                with conn:
                    conn.execute(
                        """UPDATE feedback_learned_rules
                           SET hit_count=?, distinct_days=?, last_evidenced_at=?,
                               evidence_quote=?, source_tag=?, source_priority=?,
                               evidence_seqs_json=?, bucket_topic=?, updated_at=?
                           WHERE id=?""",
                        (
                            new_hits,
                            new_days,
                            new_evidenced_at,
                            new_quote,
                            new_tag,
                            new_prio,
                            _serialize_evidence_map(merged_map),
                            new_topic,
                            now_ts,
                            rid,
                        ),
                    )
                if row["status"] == "active":
                    _, demoted_ids = _upsert_rule_in_markdown(
                        data_dir,
                        target_file=row["target_file"],
                        rule_id=rid,
                        rule_text=row["rule_text"],
                        source_tag=new_tag,
                    )
                    _archive_demoted_rules(conn, demoted_ids, now_ts=now_ts)
                    stats["rules_updated"] += 1
            if (
                row["status"] == "observing"
                and new_days >= THUMBS_UP_PROMOTE_MIN_DAYS
                and new_hits >= THUMBS_UP_PROMOTE_MIN_HITS
            ):
                if self._insert_pending_proposal(
                    conn,
                    sig=row["signature"],
                    rule_text=row["rule_text"],
                    target_file=row["target_file"],
                    category="thumb" if row["category"] == "observing" else row["category"],
                    source_tag=new_tag,
                    evidence_quote=new_quote,
                    evidence_map=merged_map,
                    source_priority=new_prio,
                    bucket_topic=new_topic,
                    now_ts=now_ts,
                ):
                    stats["proposals_added"] += 1

        elif op == "weaken_rule":
            if not bucket.promotion_eligible or bucket.instance_decline:
                # Guardrail 3 & m-1: single reasonless decline or non-promotable bucket must never archive active rules.
                stats["skipped_guardrail"] += 1
                return
            rid = str(item.get("rule_id") or "").strip()
            row = conn.execute("SELECT * FROM feedback_learned_rules WHERE id=?", (rid,)).fetchone()
            existing_prio = _safe_int(row["source_priority"], RULE_PRIORITY["implicit"]) if row is not None else 0
            if (
                row is None
                or row["status"] != "active"
                or int(row["user_edited"]) == 1
                or op_priority < existing_prio
            ):
                # Guardrail 4 & P2-6: never weaken user-edited or higher-priority rules with lower-priority evidence.
                stats["skipped_guardrail"] += 1
                return
            with conn:
                conn.execute(
                    "UPDATE feedback_learned_rules SET status='archived', updated_at=? WHERE id=?",
                    (now_ts, rid),
                )
            _remove_rule_from_markdown(
                data_dir,
                target_file=row["target_file"],
                rule_id=rid,
                rule_text=row["rule_text"],
            )
            stats["rules_updated"] += 1

        elif op == "supersede_rule":
            if not bucket.promotion_eligible:
                stats["skipped_guardrail"] += 1
                return
            old_rid = str(item.get("old_rule_id") or item.get("rule_id") or "").strip()
            new_text = _redact_grant_tokens(str(item.get("rule_text") or "").strip())[:360]
            old_row = conn.execute("SELECT * FROM feedback_learned_rules WHERE id=?", (old_rid,)).fetchone()
            existing_prio = _safe_int(old_row["source_priority"], RULE_PRIORITY["implicit"]) if old_row is not None else 0
            if (
                old_row is None
                or not new_text
                or int(old_row["user_edited"]) == 1
                or op_priority < existing_prio
            ):
                stats["skipped_guardrail"] += 1
                return
            target_file = str(item.get("target_file") or old_row["target_file"]).strip()
            if target_file not in ALLOWED_TARGET_FILES:
                stats["skipped_guardrail"] += 1
                return
            new_sig = rule_signature(target_file, new_text)
            if _matches_revoked_rule(target_file, new_text, revoked_sigs, revoked_fps):
                stats["skipped_guardrail"] += 1
                return
            # Prevent UNIQUE(signature) IntegrityError when new signature collides with another existing rule.
            conflict = conn.execute(
                "SELECT id FROM feedback_learned_rules WHERE signature=? AND id != ?",
                (new_sig, old_rid),
            ).fetchone()
            if conflict is not None:
                stats["skipped_guardrail"] += 1
                return
            existing_map = _parse_evidence_map(old_row["evidence_seqs_json"])
            merged_map, new_hits, new_days, _ = _merge_evidence(
                existing_map,
                bucket.evidence_map,
                existing_hits=_safe_int(old_row["hit_count"], 1, min_val=1),
                existing_days=_safe_int(old_row["distinct_days"], 1, min_val=1),
            )
            new_prio = max(existing_prio, op_priority)
            new_tag = str(item.get("source_tag") or old_row["source_tag"]).strip()[:48]
            new_quote = _redact_grant_tokens(str(item.get("evidence_quote") or old_row["evidence_quote"]).strip())[:300]
            if old_row["target_file"] != target_file:
                _remove_rule_from_markdown(
                    data_dir,
                    target_file=old_row["target_file"],
                    rule_id=old_rid,
                    rule_text=old_row["rule_text"],
                )
            with conn:
                conn.execute(
                    """UPDATE feedback_learned_rules
                       SET signature=?, rule_text=?, target_file=?, source_tag=?,
                           evidence_quote=?, hit_count=?, distinct_days=?,
                           source_priority=?, evidence_seqs_json=?, bucket_topic=?,
                           last_evidenced_at=?, updated_at=?
                       WHERE id=?""",
                    (
                        new_sig,
                        new_text,
                        target_file,
                        new_tag,
                        new_quote,
                        new_hits,
                        new_days,
                        new_prio,
                        _serialize_evidence_map(merged_map),
                        bucket.topic,
                        max(float(old_row["last_evidenced_at"] or 0.0), bucket.latest_ts),
                        now_ts,
                        old_rid,
                    ),
                )
            if old_row["status"] == "active":
                _, demoted_ids = _upsert_rule_in_markdown(
                    data_dir,
                    target_file=target_file,
                    rule_id=old_rid,
                    rule_text=new_text,
                    source_tag=new_tag,
                )
                _archive_demoted_rules(conn, demoted_ids, now_ts=now_ts)
            stats["rules_updated"] += 1
        else:
            stats["skipped_guardrail"] += 1

    @staticmethod
    def _insert_pending_proposal(
        conn: sqlite3.Connection,
        *,
        sig: str,
        rule_text: str,
        target_file: str,
        category: str,
        source_tag: str,
        evidence_quote: str,
        evidence_map: dict[str, str] | None = None,
        source_priority: int = RULE_PRIORITY["repeated_thumb"],
        bucket_topic: str = "",
        now_ts: float,
    ) -> bool:
        # Skip if already pending or already active with same signature.
        existing_prop = conn.execute(
            "SELECT 1 FROM feedback_preference_proposals WHERE signature=? AND status='pending' LIMIT 1",
            (sig,),
        ).fetchone()
        if existing_prop is not None:
            return False
        existing_rule = conn.execute(
            "SELECT 1 FROM feedback_learned_rules WHERE signature=? AND status='active' LIMIT 1",
            (sig,),
        ).fetchone()
        if existing_rule is not None:
            return False
        prop_id = f"prop_{uuid.uuid4().hex[:12]}"
        with conn:
            conn.execute(
                """INSERT INTO feedback_preference_proposals(
                       id, rule_text, target_file, category, source_tag,
                       evidence_quote, signature, status, source_priority, bucket_topic,
                       evidence_seqs_json, created_at, decided_at
                   ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,NULL)""",
                (
                    prop_id,
                    rule_text,
                    target_file,
                    category,
                    source_tag,
                    evidence_quote,
                    sig,
                    "pending",
                    int(source_priority),
                    str(bucket_topic or ""),
                    _serialize_evidence_map(evidence_map or {}),
                    now_ts,
                ),
            )
        return True

    @staticmethod
    def _upsert_observing_rule(
        conn: sqlite3.Connection,
        *,
        sig: str,
        rule_text: str,
        target_file: str,
        source_tag: str,
        evidence_quote: str,
        evidence_map: dict[str, str] | None = None,
        source_priority: int = RULE_PRIORITY["repeated_thumb"],
        bucket_topic: str = "",
        now_ts: float,
    ) -> str:
        incoming_map = dict(evidence_map or {})
        existing = conn.execute(
            "SELECT * FROM feedback_learned_rules WHERE signature=?",
            (sig,),
        ).fetchone()
        if existing is not None:
            existing_map = _parse_evidence_map(existing["evidence_seqs_json"])
            merged_map, new_hits, new_days, _ = _merge_evidence(
                existing_map,
                incoming_map,
                existing_hits=_safe_int(existing["hit_count"], 1, min_val=1),
                existing_days=_safe_int(existing["distinct_days"], 1, min_val=1),
            )
            new_prio = max(_safe_int(existing["source_priority"], RULE_PRIORITY["implicit"]), int(source_priority))
            with conn:
                conn.execute(
                    """UPDATE feedback_learned_rules
                       SET hit_count=?, distinct_days=?, last_evidenced_at=?,
                           source_priority=?, evidence_seqs_json=?, bucket_topic=?, updated_at=?
                       WHERE id=?""",
                    (
                        new_hits,
                        new_days,
                        now_ts,
                        new_prio,
                        _serialize_evidence_map(merged_map),
                        str(existing["bucket_topic"] or bucket_topic),
                        now_ts,
                        existing["id"],
                    ),
                )
            return str(existing["id"])
        rule_id = f"rule_{uuid.uuid4().hex[:12]}"
        init_hits = max(1, len(incoming_map))
        init_days = max(1, len({d for d in incoming_map.values() if d and d != "unknown"})) if incoming_map else 1
        with conn:
            conn.execute(
                """INSERT INTO feedback_learned_rules(
                       id, signature, rule_text, target_file, category, status,
                       source_tag, evidence_quote, hit_count, distinct_days,
                       last_evidenced_at, user_edited, source_priority, evidence_seqs_json,
                       bucket_topic, created_at, updated_at
                   ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                (
                    rule_id,
                    sig,
                    rule_text,
                    target_file,
                    "observing",
                    "observing",
                    source_tag,
                    evidence_quote,
                    init_hits,
                    init_days,
                    now_ts,
                    0,
                    int(source_priority),
                    _serialize_evidence_map(incoming_map),
                    str(bucket_topic or ""),
                    now_ts,
                    now_ts,
                ),
            )
        return rule_id

    @staticmethod
    def _upsert_active_rule(
        conn: sqlite3.Connection,
        data_dir: Path,
        *,
        sig: str,
        rule_text: str,
        target_file: str,
        category: str,
        source_tag: str,
        evidence_quote: str,
        evidence_map: dict[str, str] | None = None,
        source_priority: int = RULE_PRIORITY["explicit_reason"],
        bucket_topic: str = "",
        now_ts: float,
    ) -> str:
        incoming_map = dict(evidence_map or {})
        existing = conn.execute(
            "SELECT * FROM feedback_learned_rules WHERE signature=?",
            (sig,),
        ).fetchone()
        if existing is not None:
            rid = str(existing["id"])
            existing_prio = _safe_int(existing["source_priority"], RULE_PRIORITY["implicit"])
            if int(existing["user_edited"]) == 1 or int(source_priority) < existing_prio:
                return ""
            existing_map = _parse_evidence_map(existing["evidence_seqs_json"])
            merged_map, new_hits, new_days, _ = _merge_evidence(
                existing_map,
                incoming_map,
                existing_hits=_safe_int(existing["hit_count"], 1, min_val=1),
                existing_days=_safe_int(existing["distinct_days"], 1, min_val=1),
            )
            with conn:
                conn.execute(
                    """UPDATE feedback_learned_rules
                       SET rule_text=?, target_file=?, category=?, status='active',
                           source_tag=?, evidence_quote=?,
                           hit_count=?, distinct_days=?, source_priority=?,
                           evidence_seqs_json=?, bucket_topic=?,
                           last_evidenced_at=?, updated_at=?
                       WHERE id=?""",
                    (
                        rule_text,
                        target_file,
                        category,
                        source_tag,
                        evidence_quote,
                        new_hits,
                        new_days,
                        max(existing_prio, int(source_priority)),
                        _serialize_evidence_map(merged_map),
                        str(bucket_topic or existing["bucket_topic"] or ""),
                        now_ts,
                        now_ts,
                        rid,
                    ),
                )
        else:
            rid = f"rule_{uuid.uuid4().hex[:12]}"
            init_hits = max(1, len(incoming_map))
            init_days = max(1, len({d for d in incoming_map.values() if d and d != "unknown"})) if incoming_map else 1
            with conn:
                conn.execute(
                    """INSERT INTO feedback_learned_rules(
                           id, signature, rule_text, target_file, category, status,
                           source_tag, evidence_quote, hit_count, distinct_days,
                           last_evidenced_at, user_edited, source_priority, evidence_seqs_json,
                           bucket_topic, created_at, updated_at
                       ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                    (
                        rid,
                        sig,
                        rule_text,
                        target_file,
                        category,
                        "active",
                        source_tag,
                        evidence_quote,
                        init_hits,
                        init_days,
                        now_ts,
                        0,
                        int(source_priority),
                        _serialize_evidence_map(incoming_map),
                        str(bucket_topic or ""),
                        now_ts,
                        now_ts,
                    ),
                )
        _, demoted_ids = _upsert_rule_in_markdown(
            data_dir,
            target_file=target_file,
            rule_id=rid,
            rule_text=rule_text,
            source_tag=source_tag,
        )
        _archive_demoted_rules(conn, demoted_ids, now_ts=now_ts)
        return rid


def run_idle_consolidation(
    data_dir: str | Path,
    *,
    now_ts: float | None = None,
    force: bool = False,
    oneshot_runner: Any = None,
    stop: threading.Event | None = None,
    registry: FeedbackSignalRegistry | None = None,
) -> dict[str, Any]:
    """Entry point wired into ContextService idle dispatch."""
    consolidator = FeedbackConsolidator(registry=registry)
    if not force and not consolidator.should_run(data_dir, now_ts=now_ts):
        return {"status": "skipped", "reason": "threshold_not_met"}
    return consolidator.consolidate(
        data_dir,
        now_ts=now_ts,
        force=force,
        oneshot_runner=oneshot_runner,
        stop=stop,
    )


# ── 5. Phase 3 Learned Preferences Management API ──────────────────────────────


def _format_proposal_row(row: sqlite3.Row) -> dict[str, Any]:
    return {
        "id": row["id"],
        "rule_text": row["rule_text"],
        "target_file": row["target_file"],
        "category": row["category"],
        "source_tag": row["source_tag"],
        "evidence_quote": row["evidence_quote"],
        "status": row["status"],
        "created_at": row["created_at"],
        "decided_at": row["decided_at"],
    }


def _format_rule_row(row: sqlite3.Row) -> dict[str, Any]:
    return {
        "id": row["id"],
        "rule_text": row["rule_text"],
        "target_file": row["target_file"],
        "category": row["category"],
        "status": row["status"],
        "source_tag": row["source_tag"],
        "evidence_quote": row["evidence_quote"],
        "hit_count": int(row["hit_count"]),
        "distinct_days": int(row["distinct_days"]),
        "last_evidenced_at": row["last_evidenced_at"],
        "user_edited": bool(row["user_edited"]),
        "created_at": row["created_at"],
        "updated_at": row["updated_at"],
    }


def list_learned_preferences(data_dir: str | Path, *, now_ts: float | None = None) -> dict[str, Any]:
    """Pure read-only query returning pending preference proposals and active/observing learned rules."""
    base = Path(data_dir)
    if not (base / "runtime" / "conversation.sqlite").is_file():
        return {"pending_proposals": [], "items": [], "counts": {"pending": 0, "active": 0, "observing": 0}}
    conn = _open_conversation_db(base, readonly=True)
    if conn is None:
        return {"pending_proposals": [], "items": [], "counts": {"pending": 0, "active": 0, "observing": 0}}
    with closing(conn):
        proposals = (
            [
                _format_proposal_row(r)
                for r in conn.execute(
                    "SELECT * FROM feedback_preference_proposals WHERE status='pending' ORDER BY created_at DESC LIMIT 50"
                ).fetchall()
            ]
            if _table_exists(conn, "feedback_preference_proposals")
            else []
        )
        items = (
            [
                _format_rule_row(r)
                for r in conn.execute(
                    "SELECT * FROM feedback_learned_rules WHERE status IN ('active', 'observing') ORDER BY CASE status WHEN 'active' THEN 0 ELSE 1 END, updated_at DESC LIMIT 100"
                ).fetchall()
            ]
            if _table_exists(conn, "feedback_learned_rules")
            else []
        )
    return {
        "pending_proposals": proposals,
        "items": items,
        "counts": {
            "pending": len(proposals),
            "active": sum(1 for it in items if it["status"] == "active"),
            "observing": sum(1 for it in items if it["status"] == "observing"),
        },
    }


def decide_preference_proposal(
    data_dir: str | Path,
    proposal_id: str,
    action: str,
    *,
    now_ts: float | None = None,
) -> dict[str, Any]:
    """Approve (write to Markdown + active rule) or reject (write revoked tombstone) a preference proposal."""
    base = Path(data_dir)
    pid = str(proposal_id or "").strip()
    act = str(action or "").strip().lower()
    if not pid:
        raise ValueError("Missing proposal_id")
    if act not in ("approve", "reject"):
        raise ValueError("action must be 'approve' or 'reject'")
    ts = float(time.time() if now_ts is None else now_ts)
    conn = _open_conversation_db(base, readonly=False)
    assert conn is not None
    with closing(conn):
        prop = conn.execute(
            "SELECT * FROM feedback_preference_proposals WHERE id=?",
            (pid,),
        ).fetchone()
        if prop is None:
            raise LookupError("Preference proposal not found")
        target_status = "approved" if act == "approve" else "rejected"
        if prop["status"] == target_status:
            existing_rule = conn.execute(
                "SELECT * FROM feedback_learned_rules WHERE signature=?",
                (prop["signature"],),
            ).fetchone()
            return {
                "ok": True,
                "changed": False,
                "proposal": _format_proposal_row(prop),
                "item": _format_rule_row(existing_rule) if existing_rule and act == "approve" else None,
            }
        if prop["status"] != "pending":
            raise ValueError(f"Proposal already {prop['status']}")

        if act == "approve":
            sig = prop["signature"]
            prop_keys = set(prop.keys())
            prop_prio = _safe_int(
                prop["source_priority"] if "source_priority" in prop_keys else None,
                RULE_PRIORITY["repeated_decision"] if prop["category"] == "decision" else RULE_PRIORITY["repeated_thumb"],
            )
            prop_topic = str((prop["bucket_topic"] if "bucket_topic" in prop_keys else "") or "")
            prop_ev_raw = (prop["evidence_seqs_json"] if "evidence_seqs_json" in prop_keys else "{}") or "{}"
            prop_ev_map = _parse_evidence_map(prop_ev_raw)
            with conn:
                conn.execute(
                    "UPDATE feedback_preference_proposals SET status='approved', decided_at=? WHERE id=?",
                    (ts, pid),
                )
                conn.execute("DELETE FROM feedback_revoked_rules WHERE signature=?", (sig,))
                existing = conn.execute(
                    "SELECT * FROM feedback_learned_rules WHERE signature=?",
                    (sig,),
                ).fetchone()
                if existing is not None:
                    rid = str(existing["id"])
                    merged_map, new_hits, new_days, _ = _merge_evidence(
                        _parse_evidence_map(existing["evidence_seqs_json"]),
                        prop_ev_map,
                        existing_hits=_safe_int(existing["hit_count"], 1, min_val=1),
                        existing_days=_safe_int(existing["distinct_days"], 1, min_val=1),
                    )
                    conn.execute(
                        """UPDATE feedback_learned_rules
                           SET rule_text=?, target_file=?, category=?, status='active',
                               source_tag=?, evidence_quote=?, hit_count=?, distinct_days=?,
                               source_priority=MAX(source_priority, ?),
                               evidence_seqs_json=?, bucket_topic=?,
                               last_evidenced_at=?, updated_at=?
                           WHERE id=?""",
                        (
                            prop["rule_text"],
                            prop["target_file"],
                            prop["category"],
                            prop["source_tag"],
                            prop["evidence_quote"],
                            new_hits,
                            new_days,
                            prop_prio,
                            _serialize_evidence_map(merged_map),
                            prop_topic or str(existing["bucket_topic"] or ""),
                            ts,
                            ts,
                            rid,
                        ),
                    )
                else:
                    rid = f"rule_{uuid.uuid4().hex[:12]}"
                    init_hits = max(1, len(prop_ev_map))
                    init_days = max(1, len({d for d in prop_ev_map.values() if d and d != "unknown"})) if prop_ev_map else 1
                    conn.execute(
                        """INSERT INTO feedback_learned_rules(
                               id, signature, rule_text, target_file, category, status,
                               source_tag, evidence_quote, hit_count, distinct_days,
                               last_evidenced_at, user_edited, source_priority, evidence_seqs_json,
                               bucket_topic, created_at, updated_at
                           ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                        (
                            rid,
                            sig,
                            prop["rule_text"],
                            prop["target_file"],
                            prop["category"],
                            "active",
                            prop["source_tag"],
                            prop["evidence_quote"],
                            init_hits,
                            init_days,
                            ts,
                            0,
                            prop_prio,
                            _serialize_evidence_map(prop_ev_map),
                            prop_topic,
                            ts,
                            ts,
                        ),
                    )
            _, demoted_ids = _upsert_rule_in_markdown(
                base,
                target_file=prop["target_file"],
                rule_id=rid,
                rule_text=prop["rule_text"],
                source_tag=prop["source_tag"],
            )
            _archive_demoted_rules(conn, demoted_ids, now_ts=ts)
            updated_prop = conn.execute("SELECT * FROM feedback_preference_proposals WHERE id=?", (pid,)).fetchone()
            updated_rule = conn.execute("SELECT * FROM feedback_learned_rules WHERE id=?", (rid,)).fetchone()
            return {
                "ok": True,
                "changed": True,
                "proposal": _format_proposal_row(updated_prop),
                "item": _format_rule_row(updated_rule),
            }

        with conn:
            conn.execute(
                "UPDATE feedback_preference_proposals SET status='rejected', decided_at=? WHERE id=?",
                (ts, pid),
            )
            conn.execute(
                """INSERT INTO feedback_revoked_rules(signature, rule_text, target_file, revoked_at)
                   VALUES(?,?,?,?)
                   ON CONFLICT(signature) DO UPDATE SET revoked_at=excluded.revoked_at""",
                (prop["signature"], prop["rule_text"], prop["target_file"], ts),
            )
        updated_prop = conn.execute("SELECT * FROM feedback_preference_proposals WHERE id=?", (pid,)).fetchone()
        return {
            "ok": True,
            "changed": True,
            "proposal": _format_proposal_row(updated_prop),
            "item": None,
        }


def edit_learned_preference(
    data_dir: str | Path,
    rule_id: str,
    rule_text: str,
    *,
    now_ts: float | None = None,
) -> dict[str, Any]:
    """Edit a learned preference rule, mark user_edited=1 / source_tag='已编辑', and sync Markdown."""
    base = Path(data_dir)
    rid = str(rule_id or "").strip()
    clean_text = _redact_grant_tokens(str(rule_text or "").strip())[:400]
    if not rid:
        raise ValueError("Missing rule_id")
    if not clean_text:
        raise ValueError("rule_text must be non-empty")
    ts = float(time.time() if now_ts is None else now_ts)
    conn = _open_conversation_db(base, readonly=False)
    assert conn is not None
    with closing(conn):
        row = conn.execute("SELECT * FROM feedback_learned_rules WHERE id=?", (rid,)).fetchone()
        if row is None:
            raise LookupError("Learned preference not found")
        if row["status"] == "revoked":
            raise ValueError("Cannot edit a revoked preference")
        new_sig = rule_signature(row["target_file"], clean_text)
        conflict = conn.execute(
            "SELECT id FROM feedback_learned_rules WHERE signature=? AND id != ?",
            (new_sig, rid),
        ).fetchone()
        if conflict is not None:
            raise ValueError("An identical preference rule already exists")
        with conn:
            conn.execute(
                """UPDATE feedback_learned_rules
                   SET rule_text=?, signature=?, user_edited=1, source_priority=?,
                       source_tag='已编辑', last_evidenced_at=?, updated_at=?
                   WHERE id=?""",
                (clean_text, new_sig, RULE_PRIORITY["user_edited"], ts, ts, rid),
            )
            conn.execute("DELETE FROM feedback_revoked_rules WHERE signature=?", (new_sig,))
        if row["status"] == "active":
            _, demoted_ids = _upsert_rule_in_markdown(
                base,
                target_file=row["target_file"],
                rule_id=rid,
                rule_text=clean_text,
                source_tag="已编辑",
            )
            _archive_demoted_rules(conn, demoted_ids, now_ts=ts)
        updated = conn.execute("SELECT * FROM feedback_learned_rules WHERE id=?", (rid,)).fetchone()
        return {"ok": True, "changed": True, "item": _format_rule_row(updated)}


def revoke_learned_preference(
    data_dir: str | Path,
    rule_id: str,
    *,
    restore: bool = False,
    now_ts: float | None = None,
) -> dict[str, Any]:
    """Forget a learned rule (remove from Markdown + write tombstone) or undo with restore=True."""
    base = Path(data_dir)
    rid = str(rule_id or "").strip()
    if not rid:
        raise ValueError("Missing rule_id")
    ts = float(time.time() if now_ts is None else now_ts)
    conn = _open_conversation_db(base, readonly=False)
    assert conn is not None
    with closing(conn):
        row = conn.execute("SELECT * FROM feedback_learned_rules WHERE id=?", (rid,)).fetchone()
        if row is None:
            raise LookupError("Learned preference not found")
        if not restore:
            if row["status"] == "revoked":
                return {"ok": True, "changed": False, "restored": False, "item": _format_rule_row(row)}
            _remove_rule_from_markdown(
                base,
                target_file=row["target_file"],
                rule_id=rid,
                rule_text=row["rule_text"],
            )
            with conn:
                conn.execute(
                    "UPDATE feedback_learned_rules SET status='revoked', updated_at=? WHERE id=?",
                    (ts, rid),
                )
                conn.execute(
                    """INSERT INTO feedback_revoked_rules(signature, rule_text, target_file, revoked_at)
                       VALUES(?,?,?,?)
                       ON CONFLICT(signature) DO UPDATE SET revoked_at=excluded.revoked_at""",
                    (row["signature"], row["rule_text"], row["target_file"], ts),
                )
            updated = conn.execute("SELECT * FROM feedback_learned_rules WHERE id=?", (rid,)).fetchone()
            return {"ok": True, "changed": True, "restored": False, "item": _format_rule_row(updated)}

        target_status = "observing" if row["category"] == "observing" else "active"
        if row["status"] == target_status:
            return {"ok": True, "changed": False, "restored": True, "item": _format_rule_row(row)}
        with conn:
            conn.execute("DELETE FROM feedback_revoked_rules WHERE signature=?", (row["signature"],))
            conn.execute(
                "UPDATE feedback_learned_rules SET status=?, updated_at=? WHERE id=?",
                (target_status, ts, rid),
            )
        if target_status == "active":
            _, demoted_ids = _upsert_rule_in_markdown(
                base,
                target_file=row["target_file"],
                rule_id=rid,
                rule_text=row["rule_text"],
                source_tag=row["source_tag"],
            )
            _archive_demoted_rules(conn, demoted_ids, now_ts=ts)
        updated = conn.execute("SELECT * FROM feedback_learned_rules WHERE id=?", (rid,)).fetchone()
        return {"ok": True, "changed": True, "restored": True, "item": _format_rule_row(updated)}

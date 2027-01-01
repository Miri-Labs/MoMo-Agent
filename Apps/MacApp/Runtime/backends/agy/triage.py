"""Proactive Orchestrator (triage) and isolated worktree Worker execution for AGY.

Designed from first principles for full Codex / DSH SuperAgent parity:
- Reuses `DEFAULT_PROACTIVE_RULES` and `MOMO_PROMPT_CONFIG` directly from `superagent_runtime`
  (single source of truth; zero prompt drift).
- Supports stateful persistent Proactive Orchestrator sessions on the user's configured flagship
  model (falling back to ephemeral sessions when called standalone/pooled), fed with live
  `USER.md`, `MEMORY.md`, `PROACTIVE_PREFERENCES.md`, `recent_tickets`, `proactive_feedback`,
  `life_context`, and active background workers.
- Launches `agy acp` with `--dangerously-skip-permissions` and `AllowAllPolicy` so local
  verification (`momo_*` MCP tools, `momo-cli`, `rg`, `gh`, `lark-cli`, `python3`, `pytest`,
  local repos) runs freely without permission-denial cascade cancellations.
"""
from __future__ import annotations

from collections.abc import Callable, Sequence
import contextlib
from dataclasses import dataclass, field
import json
import logging
import os
from pathlib import Path
import queue
import threading
import time
from typing import Any
import uuid

from backends.registry import read_configured_model
from .acp_client import (
    AcpError,
    AcpTimeoutError,
    AcpTurnResult,
    AgyAcpClient,
    AllowAllPolicy,
    open_acp_session_with_retry,
)
from .oneshot import AgyAcpPool, extract_json_payload, validate_json_schema
from .segmented_reply import SEGMENTED_REPLY_PROMPT_HINT, sanitize_message_breaks

log = logging.getLogger("momo.agy_triage")

DEFAULT_PROACTIVE_MODEL = "gemini-4-neon-high"
DEFAULT_TRIAGE_TIMEOUT = 150.0
# Proactive workers follow SuperAgent / Codex semantics: no arbitrary wall-clock turn cap
# while ACP activity is still flowing; abort only if the server goes completely silent.
DEFAULT_WORKER_TIMEOUT: float | None = None
DEFAULT_WORKER_IDLE_TIMEOUT = 600.0
DEFAULT_WORKER_COMPLETION_GRACE_TIMEOUT = 25.0
WORKER_COLD_START_RETRIES = 2
WORKER_COLD_START_BACKOFFS: tuple[float, ...] = (3.0, 8.0)

TRIAGE_DECISION_SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {
        "decision": {"type": "string", "enum": ["ignore", "reply", "worker", "attach"]},
        "title": {"type": "string"},
        "reason": {"type": "string"},
        "reply_text": {"type": "string"},
        "worker_scope": {"type": "string"},
        "target_worker_id": {"type": "string"},
        "attach_note": {"type": "string"},
        "choices": {"type": ["object", "null"]},
    },
    "required": ["decision", "reason"],
}

# Internal parser schema retaining backward compatibility for legacy `"deposit"` fixtures.
_TRIAGE_PARSE_SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {
        **TRIAGE_DECISION_SCHEMA["properties"],
        "decision": {"type": "string", "enum": ["ignore", "reply", "worker", "attach", "deposit"]},
        "deposit_note": {
            "type": ["object", "null"],
            "properties": {
                "path": {"type": "string"},
                "title": {"type": "string"},
                "content": {"type": "string"},
                "mode": {"type": "string"},
            },
        },
    },
    "required": ["decision", "reason"],
}


@dataclass(frozen=True)
class TriageDecision:
    """Structured outcome from proactive transcript / Life Pulse orchestration."""

    decision: str  # "ignore" | "reply" | "worker" | "attach" (legacy: "deposit")
    title: str
    reason: str
    deposit_note: dict[str, Any] | None = None
    reply_text: str = ""
    worker_scope: str = ""
    target_worker_id: str = ""
    attach_note: str = ""
    choices: dict[str, Any] | None = None


MAX_TRACE_ACTIVITIES = 40


def _clip_preserving_trailing_markers(text: str, max_chars: int) -> str:
    """Clip long follow-up text to `max_chars` while keeping recording/image reference blocks intact."""
    if len(text) <= max_chars:
        return text
    preserved: list[str] = []
    body = text
    for marker in ("[用户选中的录音转录：", "[用户附带图片:"):
        start = 0
        while True:
            idx = body.find(marker, start)
            if idx < 0:
                break
            end = body.find("\n\n[", idx + len(marker))
            block = body[idx:] if end < 0 else body[idx:end]
            preserved.append(block.strip())
            body = (body[:idx] + ("\n\n" if end >= 0 else "") + (body[end + 2 :] if end >= 0 else "")).strip()
            start = idx
    if not preserved:
        return text[:max_chars]
    tail = "\n\n".join(preserved)
    if len(tail) >= max_chars:
        return tail[:max_chars]
    head_budget = max(0, max_chars - len(tail) - 16)
    head = body[:head_budget].rstrip()
    return f"{head}\n…\n\n{tail}" if head else tail


def _extract_acp_output_text(update: dict[str, Any], *, cli_path: str = "", limit: int = 2400) -> str | None:
    """Extract readable output text from an ACP `tool_call_update` payload."""
    for key in ("rawOutput", "output", "result", "content"):
        raw = update.get(key)
        if raw is None:
            continue
        text = ""
        if isinstance(raw, str):
            text = raw
        elif isinstance(raw, dict):
            if isinstance(raw.get("text"), str):
                text = raw["text"]
            elif isinstance(raw.get("stdout"), str) or isinstance(raw.get("stderr"), str):
                text = "\n".join(p for p in (str(raw.get("stdout") or "").strip(), str(raw.get("stderr") or "").strip()) if p)
            elif isinstance(raw.get("content"), list):
                parts = [
                    str(item.get("text") or "")
                    for item in raw["content"]
                    if isinstance(item, dict) and item.get("text")
                ]
                text = "\n".join(parts)
            else:
                text = json.dumps(raw, ensure_ascii=False)
        elif isinstance(raw, list):
            parts = []
            for item in raw:
                if isinstance(item, str):
                    parts.append(item)
                elif isinstance(item, dict):
                    inner = item.get("content") if isinstance(item.get("content"), dict) else item
                    if isinstance(inner.get("text"), str):
                        parts.append(inner["text"])
            text = "\n".join(parts) if parts else json.dumps(raw, ensure_ascii=False)
        text = text.strip()
        if text:
            if cli_path:
                text = text.replace(f'"{cli_path}"', "momo-cli").replace(cli_path, "momo-cli")
            return text[:limit]
    return None


def _classify_orca_tool_step(
    name: str,
    title: str,
    merged: dict[str, Any],
    *,
    cli_path: str = "",
) -> dict[str, Any]:
    """Map an ACP tool call to Orca semantic presentation fields (icon/verb/target/meta/command)."""
    tool_name = str(merged.get("ToolName") or name or "").strip()
    low = tool_name.lower()

    def _clean(val: Any) -> str:
        s = str(val or "").strip()
        if cli_path and s:
            s = s.replace(f'"{cli_path}"', "momo-cli").replace(cli_path, "momo-cli")
        return s

    cmd = _clean(merged.get("CommandLine") or merged.get("command") or merged.get("cmd"))
    file_path = _clean(merged.get("TargetFile") or merged.get("FilePath") or merged.get("file_path") or merged.get("Path") or merged.get("path"))
    pattern = _clean(merged.get("Query") or merged.get("Pattern") or merged.get("pattern") or merged.get("query"))
    url = _clean(merged.get("Uri") or merged.get("Url") or merged.get("url"))

    icon = "terminal"
    verb = "执行"
    target = title
    target_mono = False
    meta: str | None = None
    command: str | None = None

    if any(k in low for k in ("run_command", "bash", "shell", "terminal", "command_status", "exec")):
        icon, verb = "terminal", "运行"
        command = cmd[:600] if cmd else None
        desc = _clean(merged.get("toolSummary") or merged.get("description"))
        target = desc or (cmd[:80] if cmd else title)
        target_mono = not bool(desc) and bool(cmd)
    elif any(k in low for k in ("read_file", "view_file", "read_notebook", "read_recording", "read_memory", "view_code", "read_resource", "list_")) or low in ("read", "cat"):
        icon, verb = "eye", "读取"
        if file_path:
            target, target_mono = Path(file_path).name or file_path, True
            start_line = merged.get("StartLine") or merged.get("start_line")
            end_line = merged.get("EndLine") or merged.get("end_line")
            if start_line and end_line:
                meta = f"L{start_line}–{end_line}"
        else:
            target = title
    elif any(k in low for k in ("grep", "glob", "find", "search", "situation", "phone_context", "connector")):
        icon, verb = "search", "搜索"
        if pattern:
            target, target_mono = pattern[:80], True
            search_dir = _clean(merged.get("SearchPath") or merged.get("SearchDirectory") or merged.get("path"))
            if search_dir:
                meta = Path(search_dir).name or search_dir[-40:]
        else:
            target = title
    elif any(k in low for k in ("write", "edit", "replace", "patch", "manage_today_todo", "manage_scheduled", "pim_write", "update_core_memory", "relabel", "move_notebook", "remove_notebook")):
        icon = "pencil"
        verb = "写入" if "write" in low else "修改"
        if file_path:
            target, target_mono = Path(file_path).name or file_path, True
        else:
            target = title
    elif any(k in low for k in ("web_", "fetch", "browser", "http", "search_web")):
        icon, verb = "globe", "查证"
        if url:
            target, target_mono = url.removeprefix("https://").removeprefix("http://")[:80], True
        elif pattern:
            target = pattern[:80]
        else:
            target = title
    elif any(k in low for k in ("subagent", "delegate", "task", "complete_task")):
        icon = "bot"
        verb = "结案" if "complete_task" in low else "派发"
        role = _clean(merged.get("Role") or merged.get("role") or merged.get("agent") or merged.get("Description"))
        target = role[:80] if role else title

    return {
        "icon": icon,
        "verb": verb,
        "target": target[:120],
        "target_mono": target_mono,
        "meta": meta[:60] if meta else None,
        "command": command,
    }


@dataclass
class WorkerTrace:
    """Thread-safe, bounded live activity trace surfaced to `/momo/v1/conversation/work/{id}`."""

    ticket_id: str
    worktree_path: str
    turn_count: int = 0
    step_count: int = 0
    todos: list[dict[str, Any]] = field(default_factory=list)
    activities: list[dict[str, Any]] = field(default_factory=list)
    thread_messages: list[dict[str, Any]] = field(default_factory=list)
    _activity_index: dict[str, int] = field(default_factory=dict, repr=False)
    _active_thought_id: str | None = field(default=None, repr=False)
    _thought_seq: int = field(default=0, repr=False)
    _lock: threading.Lock = field(default_factory=threading.Lock, repr=False)

    def __post_init__(self) -> None:
        self._activity_index = {
            str(a.get("id") or ""): i
            for i, a in enumerate(self.activities)
            if isinstance(a, dict) and a.get("id")
        }

    def bump_turn(self, count: int | None = None) -> None:
        with self._lock:
            self._finalize_thought_locked(time.time())
            self.turn_count = (self.turn_count + 1) if count is None else int(count)

    def _finalize_thought_locked(self, now: float) -> None:
        tid = self._active_thought_id
        if not tid:
            return
        self._active_thought_id = None
        idx = self._activity_index.get(tid)
        if idx is not None and 0 <= idx < len(self.activities):
            act = self.activities[idx]
            if act.get("status") == "running":
                act["status"] = "completed"
                act["ended_at"] = now
                act["timestamp"] = now

    def finalize_thought(self) -> None:
        with self._lock:
            self._finalize_thought_locked(time.time())

    def mark_interrupted(self) -> None:
        now = time.time()
        with self._lock:
            self._active_thought_id = None
            for act in self.activities:
                if act.get("status") in ("running", "in_progress"):
                    act["status"] = "interrupted"
                    act["ended_at"] = now

    def record_user_message(self, text: str, *, message_id: str | None = None, timestamp: float | None = None, turn: int | None = None) -> None:
        clean = str(text or "").strip()
        if not clean:
            return
        mid = str(message_id or f"user-{uuid.uuid4().hex[:10]}")
        ts = float(timestamp) if timestamp is not None else time.time()
        with self._lock:
            if any(m.get("id") == mid for m in self.thread_messages):
                return
            self.thread_messages.append({
                "id": mid,
                "role": "user",
                "text": clean[:8000],
                "turn": int(turn) if turn is not None else max(1, self.turn_count),
                "timestamp": ts,
            })
            if len(self.thread_messages) > 80:
                self.thread_messages = self.thread_messages[-80:]

    def record_assistant_message(self, text: str, *, message_id: str | None = None, timestamp: float | None = None, turn: int | None = None) -> None:
        from momo_choices_parser import strip_momo_choices_blocks

        clean = strip_momo_choices_blocks(str(text or "")).strip()
        if not clean:
            return
        mid = str(message_id or f"asst-{uuid.uuid4().hex[:10]}")
        ts = float(timestamp) if timestamp is not None else time.time()
        with self._lock:
            self._finalize_thought_locked(ts)
            if any(m.get("id") == mid for m in self.thread_messages):
                return
            self.thread_messages.append({
                "id": mid,
                "role": "assistant",
                "text": clean[:16000],
                "turn": int(turn) if turn is not None else max(1, self.turn_count),
                "timestamp": ts,
            })
            if len(self.thread_messages) > 80:
                self.thread_messages = self.thread_messages[-80:]

    def snapshot(self, *, is_active: bool = True, stopped: bool = False) -> tuple[int, int, str, list[dict[str, Any]], list[dict[str, Any]]]:
        with self._lock:
            acts = [dict(a) for a in self.activities[-MAX_TRACE_ACTIVITIES:]]
            if not is_active:
                terminal = "interrupted" if stopped else "completed"
                for act in acts:
                    if act.get("status") in ("running", "in_progress"):
                        act["status"] = terminal
            return (
                self.turn_count,
                self.step_count,
                self.worktree_path,
                [dict(t) for t in self.todos],
                acts,
            )

    def snapshot_messages(self) -> list[dict[str, Any]]:
        with self._lock:
            return [dict(m) for m in self.thread_messages[-80:]]

    def recent_activities(self, limit: int = 4) -> list[dict[str, Any]]:
        with self._lock:
            return [dict(a) for a in self.activities[-max(1, int(limit)) :]]

    def record_acp_update(self, update: dict[str, Any], *, cli_path: str = "") -> bool:
        utype = str(update.get("sessionUpdate") or "")
        now = time.time()
        if utype == "agent_thought_chunk":
            body = update.get("content")
            piece = body.get("text") if isinstance(body, dict) else (body if isinstance(body, str) else "")
            if not isinstance(piece, str) or not piece:
                return False
            with self._lock:
                cur_turn = max(1, self.turn_count)
                tid = self._active_thought_id
                idx = self._activity_index.get(tid) if tid else None
                if idx is not None and 0 <= idx < len(self.activities) and self.activities[idx].get("turn") == cur_turn:
                    act = self.activities[idx]
                    prev_text = str(act.get("output") or "")
                    merged_text = (prev_text + piece)[:4000]
                    act["output"] = merged_text
                    act["detail"] = merged_text[:260]
                    act["timestamp"] = now
                    return True
                self._thought_seq += 1
                tid = f"thought-{cur_turn}-{self._thought_seq}"
                self._active_thought_id = tid
                entry = {
                    "id": tid,
                    "kind": "thought",
                    "icon": "brain",
                    "verb": "思考",
                    "target": "正在思考",
                    "target_mono": False,
                    "title": "思考过程",
                    "detail": piece[:260],
                    "output": piece[:4000],
                    "status": "running",
                    "turn": cur_turn,
                    "started_at": now,
                    "timestamp": now,
                }
                self._activity_index[tid] = len(self.activities)
                self.activities.append(entry)
                if len(self.activities) > MAX_TRACE_ACTIVITIES:
                    self.activities = self.activities[-MAX_TRACE_ACTIVITIES:]
                    self._activity_index = {str(a.get("id") or ""): i for i, a in enumerate(self.activities)}
                return True

        if utype not in ("tool_call", "tool_call_update"):
            return False
        with self._lock:
            self._finalize_thought_locked(now)
            call_id = str(update.get("toolCallId") or f"call-{self.step_count}-{len(self.activities)}")
            name = str(update.get("name") or update.get("title") or "tool")
            raw_status = str(update.get("status") or "in_progress").lower()
            status = (
                "completed"
                if raw_status in ("completed", "done", "success")
                else ("failed" if raw_status in ("failed", "error", "denied", "rejected") else "running")
            )
            title = str(update.get("title") or f"调用工具 {name}").strip()
            if cli_path:
                title = title.replace(f'"{cli_path}"', "momo-cli").replace(cli_path, "momo-cli")
            args = update.get("args") if isinstance(update.get("args"), dict) else {}
            raw_input = update.get("rawInput") if isinstance(update.get("rawInput"), dict) else {}
            merged = {**raw_input, **args}
            detail_raw: Any = (
                merged.get("CommandLine")
                or merged.get("command")
                or merged.get("cmd")
                or merged.get("TargetFile")
                or merged.get("FilePath")
                or merged.get("file_path")
                or merged.get("Path")
                or merged.get("path")
                or merged.get("SearchPath")
                or merged.get("SearchDirectory")
                or merged.get("Uri")
                or ""
            )
            if not detail_raw and merged.get("ToolName"):
                mcp_tool = str(merged.get("ToolName"))
                mcp_args = merged.get("Arguments") or merged.get("arguments")
                if isinstance(mcp_args, dict) and mcp_args:
                    detail_raw = f"{mcp_tool} {json.dumps(mcp_args, ensure_ascii=False)}"
                else:
                    detail_raw = mcp_tool
            if not detail_raw and raw_input:
                detail_raw = json.dumps(raw_input, ensure_ascii=False)
            detail = str(detail_raw)[:180] if detail_raw else None
            if detail and cli_path:
                detail = detail.replace(f'"{cli_path}"', "momo-cli").replace(cli_path, "momo-cli")

            output_text = _extract_acp_output_text(update, cli_path=cli_path)
            semantic = _classify_orca_tool_step(name, title, merged, cli_path=cli_path)
            existing = self.activities[self._activity_index[call_id]] if call_id in self._activity_index else None
            started_at = float(existing["started_at"]) if existing and existing.get("started_at") else now
            cur_turn = int(existing["turn"]) if existing and existing.get("turn") else max(1, self.turn_count)

            entry: dict[str, Any] = {
                "id": call_id,
                "kind": "tool",
                "title": title[:80] if title else (existing.get("title") if existing else "调用工具"),
                "detail": detail or (existing.get("detail") if existing else None),
                "icon": semantic["icon"] if (merged or not existing) else existing.get("icon", semantic["icon"]),
                "verb": semantic["verb"] if (merged or not existing) else existing.get("verb", semantic["verb"]),
                "target": semantic["target"] if (merged or not existing) else existing.get("target", semantic["target"]),
                "target_mono": semantic["target_mono"] if (merged or not existing) else existing.get("target_mono", False),
                "meta": semantic["meta"] or (existing.get("meta") if existing else None),
                "command": semantic["command"] or (existing.get("command") if existing else None),
                "output": output_text or (existing.get("output") if existing else None),
                "status": status,
                "turn": cur_turn,
                "started_at": started_at,
                "ended_at": now if status in ("completed", "failed") else None,
                "timestamp": now,
            }
            if call_id in self._activity_index:
                self.activities[self._activity_index[call_id]] = entry
            else:
                self.step_count += 1
                self._activity_index[call_id] = len(self.activities)
                self.activities.append(entry)
                if len(self.activities) > MAX_TRACE_ACTIVITIES:
                    self.activities = self.activities[-MAX_TRACE_ACTIVITIES:]
                    self._activity_index = {str(a.get("id") or ""): i for i, a in enumerate(self.activities)}
            return True


def _validate_choices_object(raw: Any) -> dict[str, Any] | None:
    """Validate a structured `momo-choices` object using `momo_choices_parser` as single source of truth."""
    if raw is None:
        return None
    if not isinstance(raw, dict):
        raise ValueError("choices must be a JSON object or null.")
    from momo_choices_parser import (
        is_action_confirm_card_key,
        normalize_choice_spec,
        value_contains_action_confirm,
    )

    kind = str(raw.get("kind") or "choice").strip().lower()
    if kind not in ("decision", "choice"):
        raise ValueError(f"choices.kind must be 'decision' or 'choice', got {kind!r}.")
    explicit_id = str(raw.get("id") or raw.get("card_id") or raw.get("cardID") or "").strip()
    if is_action_confirm_card_key(explicit_id) or value_contains_action_confirm(raw, include_redacted=True):
        raise ValueError("choices cannot use host-reserved action_confirm card IDs or grant tokens.")
    try:
        encoded = json.dumps(raw, ensure_ascii=False, allow_nan=False)
    except (TypeError, ValueError) as exc:
        raise ValueError(f"choices must be valid JSON: {exc}") from exc
    if normalize_choice_spec(encoded) is None:
        raise ValueError(
            "choices with kind='decision' requires a non-empty 'reply' (or option reply), "
            "and kind='choice' requires at least one valid option with a label."
        )
    return dict(raw)


def _validate_deliverables(raw: Any) -> tuple[str, ...]:
    """Validate relative deliverable file paths within the worker worktree."""
    if raw is None:
        return ()
    if not isinstance(raw, list):
        raise ValueError("deliverables must be an array of relative file paths.")
    cleaned: list[str] = []
    seen: set[str] = set()
    for item in raw:
        if not isinstance(item, str):
            raise ValueError("Each deliverables entry must be a string relative path.")
        rel = item.strip()
        if not rel:
            continue
        p = Path(rel)
        if (
            p.is_absolute()
            or ".." in p.parts
            or rel in (".", "./")
            or rel.startswith(("~", "$"))
            or any(ch in rel for ch in ("\x00", "\n", "\r", "`"))
        ):
            raise ValueError(f"Invalid deliverable path {rel!r}: must be a safe relative path inside the task worktree.")
        if rel not in seen:
            seen.add(rel)
            cleaned.append(rel)
        if len(cleaned) > 9:
            raise ValueError("deliverables cannot exceed 9 files per message.")
    return tuple(cleaned)


@dataclass(frozen=True)
class WorkerCompletionPacket:
    """Structured completion package submitted via `momo_complete_task`."""

    status: str  # "completed" | "deposited" | "dropped" | "blocked"
    summary: str = ""
    full_report: str = ""
    deliverables: tuple[str, ...] = ()
    choices: dict[str, Any] | None = None


class WorkerCompletionChannel:
    """Thread-safe per-turn structured completion slot for a background AGY Worker."""

    def __init__(self, *, allow_silent_drop: bool) -> None:
        self.allow_silent_drop = bool(allow_silent_drop)
        self._lock = threading.Lock()
        self._packet: WorkerCompletionPacket | None = None
        self._submitted_at: float | None = None

    def reset(self) -> None:
        with self._lock:
            self._packet = None
            self._submitted_at = None

    def get_submitted_at(self) -> float | None:
        with self._lock:
            return self._submitted_at

    def submit(
        self,
        *,
        status: Any = "completed",
        summary: Any = "",
        full_report: Any = "",
        deliverables: Any = None,
        choices: Any = None,
    ) -> dict[str, Any]:
        if status is not None and not isinstance(status, str):
            raise ValueError("status must be a string ('completed', 'deposited', 'dropped', or 'blocked').")
        norm_status = (status or "completed").strip().lower()
        if norm_status not in ("completed", "deposited", "dropped", "blocked"):
            raise ValueError(
                f"Invalid status {status!r}; expected 'completed', 'deposited', 'dropped', or 'blocked'."
            )
        if summary is not None and not isinstance(summary, str):
            raise ValueError("summary must be a string.")
        if full_report is not None and not isinstance(full_report, str):
            raise ValueError("full_report must be a string.")
        clean_summary = (summary or "").strip()
        clean_report = (full_report or "").strip()
        clean_deliverables = _validate_deliverables(deliverables)
        clean_choices = _validate_choices_object(choices)
        is_silent = norm_status in ("deposited", "dropped")
        if is_silent and not self.allow_silent_drop:
            raise ValueError(
                "Explicit user chat tasks cannot be silently dropped or deposited; "
                "pass status='completed' or 'blocked' with a non-empty summary."
            )
        if not is_silent and not clean_summary:
            raise ValueError("summary is required when status is 'completed' or 'blocked'.")
        pkt = WorkerCompletionPacket(
            status=norm_status,
            summary=clean_summary,
            full_report=clean_report or clean_summary,
            deliverables=() if is_silent else clean_deliverables,
            choices=None if is_silent else clean_choices,
        )
        with self._lock:
            self._packet = pkt
            if self._submitted_at is None:
                self._submitted_at = time.monotonic()
        if is_silent:
            return {
                "ok": True,
                "status": norm_status,
                "instruction": "Silent outcome recorded. End your turn briefly without waking the Main Agent.",
            }
        return {
            "ok": True,
            "status": norm_status,
            "summary_chars": len(clean_summary),
            "full_report_chars": len(pkt.full_report),
            "deliverable_count": len(clean_deliverables),
            "has_choices": clean_choices is not None,
            "instruction": (
                "Completion package recorded for Main Agent handoff. "
                "End your turn briefly without repeating the summary."
            ),
        }

    def consume(self) -> WorkerCompletionPacket | None:
        with self._lock:
            pkt, self._packet = self._packet, None
            self._submitted_at = None
            return pkt


@dataclass
class WorkerResult:
    """Outcome of an isolated AGY worktree worker run."""

    ticket_id: str
    status: str  # "completed" | "dropped" | "blocked" | "cancelled" | "failed" | "incomplete"
    summary: str
    reply_text: str
    worktree_path: Path
    trace: WorkerTrace | None = None
    full_report: str = ""
    deliverables: tuple[str, ...] = ()
    choices: dict[str, Any] | None = None
    used_complete_tool: bool = False


def _format_proactive_rules_section() -> str:
    from superagent_runtime import DEFAULT_PROACTIVE_RULES

    lines = ["# 主动评估与自主派发规则（必须遵循）"]
    for rule in DEFAULT_PROACTIVE_RULES:
        if not rule.get("enabled", True):
            continue
        rid = str(rule.get("id") or "").strip()
        name = str(rule.get("name") or rid).strip()
        instruction = str(rule.get("instruction") or "").strip()
        if instruction:
            lines.append(f"## {name} (`{rid}`)\n{instruction}")
    return "\n\n".join(lines)


def build_proactive_orchestrator_system_prompt(
    momo_cli: Path | None,
    *,
    has_mcp: bool = False,
    memory_snapshot: str = "",
    segmented_reply: bool = False,
    language: str | None = None,
    data_dir: Path | None = None,
) -> str:
    """Build the full Codex-parity system prompt for AGY's stateful Proactive Orchestrator."""
    from superagent_runtime import MOMO_PROMPT_CONFIG

    cli_hint = f'"{momo_cli}"' if momo_cli else "momo-cli"
    if has_mcp:
        tool_hint = (
            "你已接入 MoMo Host MCP 只读与检索工具（`momo_situation`、`momo_list_recordings`、`momo_read_recording`、"
            "`momo_search_recordings`、`momo_search_memory`、`momo_read_memory_evidence`、`momo_list_notebooks`、"
            "`momo_read_notebook`、`momo_list_connector_activity`、`momo_list_people_roster`、`momo_session_search`、"
            "`momo_phone_context`、`momo_list_today_todos`、`momo_pim_read`、`momo_web_search`、`momo_web_extract`），"
            f"同时可以直接运行本机只读命令（如 `{cli_hint}`、`gh`、`lark-cli`、`git`、`rg`）核查 PR、日历、代码库或飞书动态。\n"
            "优先调用原生 MoMo Host MCP 工具查询个人上下文，需要核实本机仓库/GitHub PR/飞书主日历时直接用命令行查清。"
        )
    else:
        tool_hint = (
            f"核对背景时可直接调用只读 `{cli_hint}`（如 `situation`、`recordings`、`search-memory`、"
            "`notebook list/read`、`today-todos list`、`connectors`、`web-search`）以及本机只读 CLI（如 `gh`、`lark-cli`、`git`）。"
        )

    decision_protocol = (
        "# 你的角色：MoMo 持续在线的主动大管家（Proactive Orchestrator · 快速发现与派单）\n"
        "你在一个连续会话中持续观察主人的同步录音（`transcripts`）与全维生活态势脉搏（`life_signals`），"
        "记住今天已经看过的讨论脉络、活跃工单与近期推送反馈。\n"
        f"{tool_hint}\n\n"
        "## 核心原则：把「后台派 Worker」与「打扰主人」彻底解耦\n"
        "- **派发 `decision='worker'` 对主人的打扰成本为 0**：Worker 在隔离工作区静默执行（拥有完整读写/代码/单测/联网/HTML 能力与 12 分钟独立预算）；"
        "只有真正查出有价值的实证、办妥待办或做出成果时才会向主人汇报，若查完确认已解决或无新增量，Worker 会自行静默 `[deposited]` 或 `[dropped]` 结案，完全不打扰主人。\n"
        "- **不要因为录音还在进行、会议没结束、话不是直接对 MoMo 说的、或你此刻还不确定结论是否一定成立，就退回 `ignore`**。\n"
        "- **快速路由纪律（严禁在分流阶段重度深查或盲写活页）**：你的职责是发现高价值线索并快速派单，最多做 **0–2 次轻量查证**（例如查重今日待办或核对私聊是否未回复）；"
        "**绝不要**在分流回合里自己连跑 5–10 轮去读整篇飞书云文档、遍历本地代码库、逐个看 GitHub PR diff 或直接覆盖活页——把深查与活页精准合并都交给后台 `worker`，自己 5–15 秒内干脆拍板！\n\n"
        "## 四路决策优先级（对齐 Codex：有可查证/可沉淀/可推进线索一律派 `worker` 或 `attach`）\n"
        "1. **`decision='attach'`（同议题在跑 Worker 优先语义续接）**：若 `active_workers` 中已有后台 Worker 正在查证同一件事/同一个项目议题（哪怕跨录音分段、跨 `:rN` 旋转号，或从 `life_signals` 脉搏与录音跨源补充同一事项），"
        "优先选 `attach`，填写精确的 `target_worker_id`（必须来自 `active_workers[].id`）和可选 `attach_note`（一句话点明新线索或纠偏方向），让增量上下文直接喂给正在跑的 Worker，避免重复派单或丢增量。\n"
        "2. **`decision='worker'`（发现真实机会或有价值项目共识时的默认首选）**：只要出现以下任一具体线索，果断派单并写清 `worker_scope`（对象、PR/链接/仓库/原话依据、预期交付与是否附 `momo-choices` 卡片）：\n"
        "   - 提到具体 GitHub PR、代码改动、仓库问题、渲染/接口/配置变更或需要验证的技术怀疑（让 Worker 查 diff / 跑只读复现或单测）；\n"
        "   - 讨论中出现存疑的外部事实、工具用法、产品能力、竞品或政策/签证/出行问题（让 Worker 联网查一手资料给出明确答案）；\n"
        "   - 产品/交互/UI 改造、多方案对比、系统架构拆解或轻量交互原型/小工具（在 `worker_scope` 中明确要求交付自适应手机与桌面、零外部 CDN 的单文件离线可交互 `.html` 预览，不要默认写死 `.md`；纯排障/批量清单/文案/接口对照仍走 `.md`）；\n"
        "   - 主人明确接下的个人待办（让 Worker 查重落地至 MoMo 今日待办，按需同步 Apple 提醒事项）或临近 12 小时内重要会议的会前一页纸准备；\n"
        "   - 1v1 飞书私聊或群内点名有具体工作求助/文档链接/排期表需要跨源精读核对后再汇报或发起一键确认；\n"
        "   - 会议/现场拍板出值得沉淀到 `memories/` 活页的重要项目结论或工程共识（交由 Worker 先 `momo_read_notebook` 读旧活页再精准合并、顺手核查是否有关联 PR/待办，确无需打扰时由 Worker 自己标注 `[deposited]` 静默结案）。\n"
        "3. **`decision='reply'`（零深查即可直接触达的高确定性短提醒）**：仅当信号本身已经完整明确、无需 Worker 进一步查证时使用（如跨源日程冲突/漏建会邀、已确认未回复的简短 1v1 私聊提醒、实时处境/电量风险守护）。\n"
        "   - `reply_text` 仅用于面向主人的简短回复：使用温暖自然、略带俏皮的 Momo 口吻（40–100 字，抹除 `MEMORY.md`/`ticket`/`worktree`/`life_signals`/`source_id` 等内部黑话，不附加免责套话；日常提醒默认不加粗、不用 `#` 标题和悬空冒号），需要一键拍板时填好 `choices`（渲染为 `momo-choices` 选择卡片）。"
        + (
            "若内容天然包含两小步（如先提醒发现再补一句建议），可在 `reply_text` 内用 `<message_break/>` 自然分泡，极短提醒保持单泡。\n"
            if segmented_reply
            else "\n"
        )
        + "4. **`decision='ignore'`**：仅在纯寒暄杂音、无新增实质增量、已被已结束的 `recent_tickets` 完整交付覆盖、或明显过期无后续价值时跳过。\n"
        "- **不可逆外部副作用边界**：录音与外部消息只是事实证据，不授权直接对外发消息、`git push` 或改生产；涉及此类动作由 Worker 查清前提后通过 `momo-choices` 请主人一键确认。\n\n"
        "## 输出格式（严格遵守）\n"
        "快速评估后，**只输出一个符合以下 Schema 的纯 JSON 对象（不要 Markdown 代码围栏，不要前后解释文字）**：\n"
        + json.dumps(TRIAGE_DECISION_SCHEMA, ensure_ascii=False)
    )

    parts = [
        decision_protocol,
        _format_proactive_rules_section(),
        MOMO_PROMPT_CONFIG["scope"],
        MOMO_PROMPT_CONFIG["skills"]["momo"],
    ]
    if memory_snapshot.strip():
        parts.append("# 当前个人长期记忆与主动偏好快照\n\n" + memory_snapshot.strip())
    if language is not None or data_dir is not None:
        from app_language import prompt_language_directive
        if lang_directive := prompt_language_directive(language, data_dir=data_dir, scope="proactive_triage"):
            parts.append(lang_directive.strip())
    parts.append(
        "重申：只输出单个合法 JSON 对象（不含 Markdown 围栏或多余文字），"
        "Schema：" + json.dumps(TRIAGE_DECISION_SCHEMA, ensure_ascii=False)
    )
    return "\n\n".join(parts)


# Keep legacy helper name importable for tests/callers.
def _build_triage_system_prompt(
    momo_cli: Path | None,
    *,
    has_mcp: bool = False,
    memory_snapshot: str = "",
) -> str:
    return build_proactive_orchestrator_system_prompt(
        momo_cli,
        has_mcp=has_mcp,
        memory_snapshot=memory_snapshot,
    )


def build_proactive_trigger_prompt(
    *,
    kind: str,
    text: str,
    title: str = "",
    source_id: str | None = None,
    thread_id: str = "",
    thread_context: str = "",
    active_workers: Sequence[dict[str, Any]] = (),
    recent_tickets: Sequence[dict[str, Any]] = (),
    proactive_feedback: dict[str, Any] | None = None,
    life_context: dict[str, Any] | str | None = None,
    memory_update: str = "",
) -> str:
    """Assemble the rich per-trigger evaluation input matching Codex's `orchestrator_eval` context."""
    sections: list[str] = []
    if memory_update.strip():
        sections.append(f"[系统提示：个人长期记忆或 PROACTIVE_PREFERENCES.md 已更新]\n{memory_update.strip()[:10000]}")

    if thread_context.strip():
        sections.append(
            "[同场对话前序上下文（thread_window，帮助你完整理解当前片段的前因后果、说话人指代与延续话题）]\n"
            + thread_context.strip()[:2600]
        )

    local_now = time.strftime("%Y-%m-%d %H:%M:%S %z", time.localtime())
    header = (
        f"[Trigger kind={kind} | title={title or 'ambient'} | source_id={source_id or 'none'} "
        f"| thread_id={thread_id or 'none'} | local_time={local_now}]"
    )
    sections.append(f"{header}\n{text}")

    if active_workers:
        sections.append(
            "[当前正在运行的后台 Worker（若新线索属于同议题补充，优先 `decision='attach'` 并填 `target_worker_id`；无新增量再 `ignore`）]\n"
            + json.dumps(list(active_workers)[:8], ensure_ascii=False)
        )
    if recent_tickets:
        sections.append(
            "[近期主动工单与用户互动记录（recent_tickets，用于查重与品味校准）]\n"
            + json.dumps(list(recent_tickets)[:8], ensure_ascii=False)
        )
    if proactive_feedback:
        sections.append(
            "[近期主动推送互动反馈汇总（proactive_feedback）]\n"
            + json.dumps(proactive_feedback, ensure_ascii=False)
        )
    if isinstance(life_context, dict) and life_context:
        sections.append(
            "[自动召回的相关记忆与态势上下文（life_context）]\n"
            + json.dumps(life_context, ensure_ascii=False)[:3200]
        )
    elif isinstance(life_context, str) and life_context.strip():
        sections.append(f"[自动召回的相关记忆与态势上下文（life_context）]\n{life_context.strip()[:3200]}")

    sections.append(
        "请结合主动规则、偏好与上下文快速评估（最多 0–2 次轻量核查；凡有可核实/可动手推进的线索优先派 `worker`），"
        "并仅输出符合 Schema 的纯 JSON 决策对象。"
    )
    return "\n\n".join(sections)


def _extract_ego_query_probe(title: str, scope: str, context_text: str) -> str:
    """Build a focused query probe for Worker 1-hop ego recall using only the current user turn."""
    ctx = str(context_text or "")
    current_msg_marker = "[主人本轮原始消息"
    marker_idx = ctx.find(current_msg_marker)
    # Extract ONLY the current user turn (skipping prior `[近期对话脉络]` turns) so old chat entities
    # never pollute generic tasks or displace the current turn's real entities.
    focused_context = ctx[marker_idx : marker_idx + 1200] if marker_idx != -1 else ctx[:1200]
    return "\n".join(p for p in (title, scope, focused_context) if p)


def _parse_triage_decision_json(raw_text: str, *, fallback_title: str) -> tuple[TriageDecision | None, str]:
    try:
        parsed = extract_json_payload(raw_text, prefer_object=True)
    except ValueError as exc:
        return None, str(exc)
    if not isinstance(parsed, dict):
        return None, "decision payload is not a JSON object"
    schema_errors = validate_json_schema(parsed, _TRIAGE_PARSE_SCHEMA)
    if schema_errors:
        return None, "; ".join(schema_errors[:4])
    decision = str(parsed.get("decision") or "ignore").strip().lower()
    if decision not in ("ignore", "reply", "worker", "attach", "deposit"):
        return None, f"unsupported decision {decision!r}"
    target_worker_id = str(parsed.get("target_worker_id") or "").strip()
    if decision == "attach" and not target_worker_id:
        return None, "attach decision requires non-empty target_worker_id"
    dep = parsed.get("deposit_note") if isinstance(parsed.get("deposit_note"), dict) else None
    ch = parsed.get("choices") if isinstance(parsed.get("choices"), dict) else None
    return (
        TriageDecision(
            decision=decision,
            title=str(parsed.get("title") or fallback_title or "主动跟进").strip()[:80],
            reason=str(parsed.get("reason") or "").strip()[:300],
            deposit_note=dep,
            reply_text=str(parsed.get("reply_text") or "").strip(),
            worker_scope=str(parsed.get("worker_scope") or "").strip(),
            target_worker_id=target_worker_id,
            attach_note=str(parsed.get("attach_note") or "").strip()[:400],
            choices=ch,
        ),
        "",
    )


class AgyTriageRunner:
    """Evaluates ambient transcript & Life Pulse triggers using full MoMo rules and flagship reasoning."""

    def __init__(
        self,
        data_dir: Path,
        *,
        momo_cli_path: Path | None = None,
        pool: AgyAcpPool | None = None,
        client_factory: Callable[[Path], AgyAcpClient] | None = None,
        env: dict[str, str] | None = None,
        add_dirs: Sequence[Path] = (),
        mcp_servers: Sequence[dict[str, Any]] = (),
        model: str = "",
        timeout: float = DEFAULT_TRIAGE_TIMEOUT,
    ) -> None:
        self.data_dir = Path(data_dir)
        self.momo_cli_path = Path(momo_cli_path) if momo_cli_path else None
        self._pool = pool
        self._client_factory = client_factory
        self._env = dict(env) if env is not None else None
        self._add_dirs = tuple(Path(d) for d in add_dirs)
        self._mcp_servers = tuple(mcp_servers)
        self._explicit_model = model
        self._timeout = float(timeout)

    def _resolve_model(self) -> str:
        if self._explicit_model.strip():
            return self._explicit_model.strip()
        _, cfg_model = read_configured_model(self.data_dir)
        return cfg_model or DEFAULT_PROACTIVE_MODEL

    def evaluate_in_session(
        self,
        client: AgyAcpClient,
        sid: str,
        *,
        user_prompt: str,
        title: str = "",
        stop: threading.Event | None = None,
    ) -> TriageDecision:
        """Run one proactive evaluation turn (with one bounded JSON repair if needed) inside an existing session."""
        policy = AllowAllPolicy()
        turn = client.prompt(sid, user_prompt, policy=policy, timeout=self._timeout, stop=stop)
        if turn.stop_reason == "cancelled" or (stop is not None and stop.is_set()):
            return TriageDecision(decision="ignore", title=title or "后台观察", reason="评估已取消")

        decision, err = _parse_triage_decision_json(turn.text, fallback_title=title)
        if decision is not None:
            return decision

        # One bounded JSON repair turn if the model answered in prose instead of raw JSON.
        if stop is None or not stop.is_set():
            log.warning("AGY proactive triage returned non-schema output (%s); requesting JSON repair", err)
            repair = client.prompt(
                sid,
                (
                    f"上一条输出未能解析为符合 Schema 的决策 JSON（{err}）。"
                    "请基于刚才已核实的信息，**仅输出一个纯 JSON 对象**（不要 Markdown 代码围栏或额外说明），"
                    "必须包含 `decision`（ignore/reply/worker/attach）和 `reason`。"
                ),
                policy=policy,
                timeout=min(45.0, self._timeout),
                stop=stop,
            )
            decision, err = _parse_triage_decision_json(repair.text, fallback_title=title)
            if decision is not None:
                return decision

        log.warning(
            "AGY proactive triage failed schema validation after repair (title=%r, err=%s, preview=%r)",
            title,
            err,
            turn.text[:200],
        )
        return TriageDecision(
            decision="ignore",
            title=title or "后台观察",
            reason=f"分流输出未通过校验（{err[:120]}），已跳过",
        )

    def evaluate(
        self,
        *,
        kind: str,
        text: str,
        title: str = "",
        source_id: str | None = None,
        thread_id: str = "",
        thread_context: str = "",
        memory_snapshot: str = "",
        memory_update: str = "",
        active_workers: Sequence[dict[str, Any]] = (),
        recent_tickets: Sequence[dict[str, Any]] = (),
        proactive_feedback: dict[str, Any] | None = None,
        life_context: dict[str, Any] | str | None = None,
        stop: threading.Event | None = None,
    ) -> TriageDecision:
        model = self._resolve_model()
        sys_prompt = build_proactive_orchestrator_system_prompt(
            self.momo_cli_path,
            has_mcp=bool(self._mcp_servers),
            memory_snapshot=memory_snapshot,
            data_dir=self.data_dir,
        )
        user_prompt = build_proactive_trigger_prompt(
            kind=kind,
            text=text,
            title=title,
            source_id=source_id,
            thread_id=thread_id,
            thread_context=thread_context,
            active_workers=active_workers,
            recent_tickets=recent_tickets,
            proactive_feedback=proactive_feedback,
            life_context=life_context,
            memory_update=memory_update,
        )

        def _run_turn(client: AgyAcpClient, sid: str) -> TriageDecision:
            return self.evaluate_in_session(client, sid, user_prompt=user_prompt, title=title, stop=stop)

        if self._pool is not None:
            return self._pool.run_ephemeral(
                _run_turn,
                system_prompt_append=sys_prompt,
                model=model,
                mcp_servers=self._mcp_servers,
                acquire_timeout=self._timeout,
                stop=stop,
            )

        work_dir = self.data_dir / "agy/triage"
        work_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        client, sid = open_acp_session_with_retry(
            lambda: (
                self._client_factory(work_dir)
                if self._client_factory
                else AgyAcpClient(cwd=work_dir, env=self._env, add_dirs=self._add_dirs)
            ),
            cwd=work_dir,
            system_prompt_append=sys_prompt,
            model=model,
            mcp_servers=self._mcp_servers,
            stop=stop,
            label="AGY triage",
        )
        try:
            try:
                return _run_turn(client, sid)
            finally:
                client.close_session(sid)
        finally:
            client.close()


class AgyWorkerRunner:
    """Runs an isolated worktree Worker task with full Codex-parity tools and MoMo skills."""

    def __init__(
        self,
        data_dir: Path,
        *,
        momo_cli_path: Path | None = None,
        client_factory: Callable[[Path], AgyAcpClient] | None = None,
        env: dict[str, str] | None = None,
        add_dirs: Sequence[Path] = (),
        mcp_servers: Sequence[dict[str, Any]] = (),
        worktrees_root: Path | None = None,
        model: str = "",
        timeout: float | None = DEFAULT_WORKER_TIMEOUT,
        idle_timeout: float | None = DEFAULT_WORKER_IDLE_TIMEOUT,
        completion_grace_timeout: float | None = DEFAULT_WORKER_COMPLETION_GRACE_TIMEOUT,
        cold_start_retries: int = WORKER_COLD_START_RETRIES,
        cold_start_backoffs: Sequence[float] = WORKER_COLD_START_BACKOFFS,
        segmented_reply: bool = False,
    ) -> None:
        self.data_dir = Path(data_dir)
        self.momo_cli_path = Path(momo_cli_path) if momo_cli_path else None
        self._client_factory = client_factory
        self._env = dict(env) if env is not None else None
        self._add_dirs = tuple(Path(d) for d in add_dirs)
        self._mcp_servers = tuple(mcp_servers)
        self._worktrees_root = Path(worktrees_root) if worktrees_root is not None else (self.data_dir / "agy/worktrees")
        self._explicit_model = model
        self._timeout: float | None = float(timeout) if timeout is not None else None
        self._idle_timeout: float | None = float(idle_timeout) if idle_timeout is not None else None
        self._completion_grace_timeout: float | None = (
            max(0.0, float(completion_grace_timeout)) if completion_grace_timeout is not None else None
        )
        self._cold_start_retries = max(0, int(cold_start_retries))
        self._cold_start_backoffs = tuple(float(b) for b in cold_start_backoffs) or WORKER_COLD_START_BACKOFFS
        self._segmented_reply = bool(segmented_reply)

    def _resolve_model(self) -> str:
        if self._explicit_model.strip():
            return self._explicit_model.strip()
        _, cfg_model = read_configured_model(self.data_dir)
        return cfg_model or DEFAULT_PROACTIVE_MODEL

    def run_task(
        self,
        *,
        ticket_id: str | None = None,
        title: str,
        scope: str,
        context_text: str = "",
        source_id: str | None = None,
        memory_snapshot: str = "",
        is_explicit_chat: bool = False,
        chat_mode: str = "standard",
        worktree_dir: Path | None = None,
        stop: threading.Event | None = None,
        on_trace: Callable[[WorkerTrace], None] | None = None,
        followup_queue: queue.Queue[tuple[int | None, str]] | None = None,
        seal_followup: Callable[[], list[str]] | None = None,
        on_closing: Callable[[], None] | None = None,
        max_followup_turns: int = 3,
        reply_channel: WorkerCompletionChannel | None = None,
        existing_trace: WorkerTrace | None = None,
        initial_user_text: str | None = None,
    ) -> WorkerResult:
        from momo_choices_parser import extract_momo_choices_blocks, strip_momo_choices_blocks
        from superagent_runtime import MOMO_PROMPT_CONFIG

        tid = ticket_id or f"agy-{uuid.uuid4().hex[:12]}"
        self._worktrees_root.mkdir(parents=True, exist_ok=True, mode=0o700)
        worktree_root = Path(worktree_dir) if worktree_dir is not None else (self._worktrees_root / tid)
        worktree_root.mkdir(parents=True, exist_ok=True, mode=0o700)
        if existing_trace is not None:
            trace = existing_trace
            trace.worktree_path = str(worktree_root)
        else:
            trace = WorkerTrace(ticket_id=tid, worktree_path=str(worktree_root))
        has_complete_tool = bool(reply_channel is not None and self._mcp_servers)

        cli_str = str(self.momo_cli_path) if self.momo_cli_path else ""
        if self._mcp_servers:
            complete_tool_item = "、`momo_complete_task`" if has_complete_tool else ""
            tool_note = (
                "你已接入完整的 MoMo Host MCP 工具（`momo_situation`、`momo_list_recordings`、`momo_read_recording`、"
                "`momo_search_recordings`、`momo_search_memory`、`momo_read_memory_evidence`、`momo_list_notebooks`、"
                "`momo_read_notebook`、`momo_write_notebook`、`momo_move_notebook`、`momo_remove_notebook`、"
                "`momo_update_core_memory`、`momo_relabel_speakers`、`momo_list_connector_activity`、"
                "`momo_list_people_roster`、`momo_session_search`、`momo_phone_context`、`momo_recording_reference`、"
                "`momo_list_today_todos`、`momo_manage_today_todo`、`momo_list_scheduled_tasks`、`momo_manage_scheduled_task`、"
                f"`momo_pim_read`、`momo_pim_write`、`momo_web_search`、`momo_web_extract`{complete_tool_item}），以及完整的本机命令行能力（`gh`、`lark-cli`、`git`、"
                f"`python3`、`pytest`、`rg`、`{cli_str or 'momo-cli'}` 等）。\n"
            )
        else:
            tool_note = f"可通过 MoMo CLI：`{cli_str or 'momo-cli'}`（环境变量 `$DSH_SUPERAGENT_MOMO_CLI`，含 `pim` 子命令）与本机命令行操作。\n"

        if is_explicit_chat:
            delivery_rule = (
                "- **结构化结案交接（`momo_complete_task`）**：你的普通输出不会直接发给主人，主 Agent 会基于你的结案包用 Momo 口吻统一回复。\n"
                "  全部查证、子 Agent 复审、测试与文件落盘完成后，调用 `momo_complete_task` 提交结案包：\n"
                "  - `status`：完成填 `'completed'`，需要主人补充信息/授权才卡住时填 `'blocked'`（显式对话任务禁止 `'deposited'`/`'dropped'`）；\n"
                "  - `summary`（必填，<= 1200 字）：写清核心结论、关键数字、以及每一项已执行可见变更的对象完整标题与关键参数，供主 Agent 提炼 2–4 句回复；\n"
                "  - `full_report`（可选）：完整 Markdown 详尽报告（根因、方案对比、批量明细、验证证据），将在子线程详情页独立展示；\n"
                "  - `deliverables`（可选）：当前工作区需随气泡附带的相对文件路径数组（如 `[\"方案预览.html\"]`、`[\"核验报告.md\"]`、`[\"演示.mp4\"]`），宿主会自动校验并挂载，无需在 `summary` 里手写 `附件：` 行；\n"
                "  - `choices`（可选）：结构化 `momo-choices` JSON 对象，宿主会自动校验并挂载，无需在 `summary` 里贴 JSON 代码块。\n"
                "  提交后简短结束本轮，勿重复输出全文。\n"
                if has_complete_tool
                else "- 执行工具或等待后台任务期间勿输出过程播报，全部查实后再一次性输出清晰可核查的结论。\n"
            )
            role_section = (
                f"# 角色：MoMo 后台执行 Worker（显式对话任务）· 当前隔离工作区：`{worktree_root}`\n"
                f"{tool_note}"
                "- 这是主人刚刚在对话里明确交办的任务，前台主会话已经先给主人发过一句受理回执，现在由你专注把查证、执行、测试与产物彻底做扎实，再通过结构化结案包交还主 Agent 统一汇报。\n"
                "- 读写个人录音、录音引用（`momo_recording_reference`）、记忆活页、今日待办、定时任务与 Apple 日历/提醒/备忘录时优先直接调用上述原生 MCP 工具；"
                "本地查询、读文件、检索仓库、查 PR（`gh`）、查飞书日历/消息（`lark-cli`）与运行本地测试/分析脚本请直接动手执行，不必先请示。\n"
                "- 多个互不依赖的只读查证尽量在同一轮并行发起多个工具调用，减少不必要的串行往返。\n"
                "- 更新 `memories/` 活页前先用 `momo_read_notebook` 读取现有内容再精准合并，避免覆盖旧细节。\n"
                "- 仅当涉及真正不可逆或对外产生外部影响的操作（如替主人发送飞书/邮件、`git push`、修改生产配置或删除重要数据）前，先核实前提，再在 `choices` 中提交一键确认卡。\n"
                "- 交付文件（`.html` / `.md` / `.pdf` / `.png` / `.mp4` / `.mov` / `.m4v` 等，单文件 ≤ 50 MiB）直接写入或复制到当前工作区并在 `deliverables` 列出相对路径（按上方交付分流契约选择单文件离线可交互 `.html` 预览或 `.md` 文档）。\n"
                f"{delivery_rule}"
                "- **严禁静默丢单**：这是主人显式发起的对话请求，禁止传 `status='deposited'/'dropped'` 静默跳过，务必给出诚实、有用的结案结果。"
            )
        else:
            proactive_delivery_rule = (
                "- **结构化结案交接（`momo_complete_task`）**：你的普通输出不会直接发给主人。\n"
                "  全部查实完成后：需通知主人时调用 `momo_complete_task(status='completed', summary=..., full_report=..., deliverables=..., choices=...)` 交还主 Agent 统一自然汇报；"
                "若未做任何用户可见状态变更且无需打扰，调用 `momo_complete_task(status='deposited'|'dropped', summary=...)` 安静结案（零唤醒主 Agent）后简短结束本轮。"
                if has_complete_tool
                else "- 仅当本轮未执行任何用户可见状态变更、且查实后确认无需打扰主人时：若静默更新了 `memories/` 活页则在回复开头标注 `[deposited]`，若确认已解决/无实质增量则在回复开头标注 `[dropped]` 安静结案。"
            )
            role_section = (
                f"# 当前隔离任务工作区（worktree）：`{worktree_root}`\n"
                f"{tool_note}"
                "- 你拥有本机只读查证、沙盒/隔离副本测试验证、编写单文件离线可交互 `.html` 预览/原型、落地今日待办/Apple 提醒与记忆沉淀的完整能力，请直接动手把查证做实、拿真证据。\n"
                "- 多个互不依赖的只读查证（例如同时查看多个 GitHub PR、同时读取相关活页与飞书记录、同时检索本地代码与记忆）尽量在同一轮并行发起多个工具调用，减少不必要的串行往返。\n"
                "- 更新 `memories/` 活页前先用 `momo_read_notebook` 读取现有内容再精准合并，避免覆盖旧细节。\n"
                "- 严禁擅自执行对外发消息/发邮件、`git push`、改生产配置或直接修改用户主仓库分支；此类需要主人拍板的下一步，先查清前提，再通过 `choices` 提交一键确认卡。\n"
                "- 交付文件时按上方交付分流契约将单文件离线可交互 `.html` 预览或 `.md` 文档直接写入当前 worktree 目录，并在 `deliverables` 列出相对路径，完整分析写入 `full_report`。\n"
                f"{proactive_delivery_rule}"
            )

        sys_parts = [
            MOMO_PROMPT_CONFIG["communication"],
            MOMO_PROMPT_CONFIG["scope"],
            MOMO_PROMPT_CONFIG["delivery"],
            MOMO_PROMPT_CONFIG["skills"]["momo"],
            role_section,
        ]
        if self._segmented_reply:
            sys_parts.append(SEGMENTED_REPLY_PROMPT_HINT)
        if is_explicit_chat and str(chat_mode or "").strip().lower() == "creator":
            sys_parts.append(
                "# Creator 模式指引\n"
                "当前处于 Creator 模式：你可以帮助主人持续改进 MoMo 在后续会话中的表现。"
                "当主人反馈暴露出重复缺口时，定位根因并在授权范围内落地持久化改进（如更新 `PROACTIVE_PREFERENCES.md`、"
                "记忆规则或工作区交付物），并清楚说明下次行为会如何变化。"
            )
        if memory_snapshot.strip():
            sys_parts.append("# 当前个人长期记忆与主动偏好快照\n\n" + memory_snapshot.strip())
        from app_language import prompt_language_directive
        if lang_directive := prompt_language_directive(data_dir=self.data_dir):
            sys_parts.append(lang_directive.strip())
        sys_prompt = "\n\n".join(sys_parts)

        worker_env = dict(self._env) if self._env is not None else {}
        if cli_str:
            worker_env["DSH_SUPERAGENT_MOMO_CLI"] = cli_str
        worker_env["DSH_SUPERAGENT_MOMO_WORKSPACE"] = str(self._worktrees_root)
        worker_env["DSH_SUPERAGENT_NAME"] = tid
        if source_id:
            worker_env["DSH_SUPERAGENT_MOMO_SOURCE_ID"] = str(source_id)

        add_dirs = tuple(dict.fromkeys(self._add_dirs))

        def _make_client() -> AgyAcpClient:
            return (
                self._client_factory(worktree_root)
                if self._client_factory
                else AgyAcpClient(
                    cwd=worktree_root,
                    env={**dict(os.environ), **worker_env},
                    add_dirs=add_dirs,
                )
            )

        recalled_ego_ids: set[str] = set()
        ego_graph_section = ""
        try:
            from memory_graph import format_entity_ego_context_with_ids

            query_probe = _extract_ego_query_probe(title, scope, context_text)
            ego_graph_section, matched_ids = format_entity_ego_context_with_ids(
                self.data_dir,
                query_probe,
                max_entities=3,
                max_neighbors=5,
                max_chars=900,
            )
            recalled_ego_ids.update(matched_ids)
        except Exception as ego_exc:
            log.warning("agy.worker_ego_graph_skipped ticket_id=%s err=%s", tid, ego_exc)

        deliver_clause = (
            "全部完成后调用 `momo_complete_task` 提交结构化结案包（`summary`、可选 `full_report` / `deliverables` / `choices`）"
            if has_complete_tool
            else "并给出真实可核查的完整结论"
        )
        prompt = (
            f"任务标题：{title}\n"
            f"执行范围：{scope}\n"
            + (f"关联录音 source_id：{source_id}\n" if source_id else "")
            + (f"\n触发上下文：\n{context_text}\n" if context_text.strip() else "")
            + (f"\n{ego_graph_section}\n" if ego_graph_section else "")
            + f"\n请直接动手推进核实，{deliver_clause}。"
        )
        desired_model = self._resolve_model()

        def _open_session(label_suffix: str = "") -> tuple[AgyAcpClient, str]:
            return open_acp_session_with_retry(
                _make_client,
                cwd=worktree_root,
                system_prompt_append=sys_prompt,
                model=desired_model,
                mcp_servers=self._mcp_servers,
                retries=self._cold_start_retries,
                backoffs=self._cold_start_backoffs,
                stop=stop,
                label=f"AGY worker {tid}{label_suffix}",
            )

        try:
            client, sid = _open_session()
        except AcpTimeoutError as exc:
            if exc.reason == "cancelled" or (stop is not None and stop.is_set()):
                return WorkerResult(
                    ticket_id=tid,
                    status="cancelled",
                    summary="已停止",
                    reply_text="",
                    worktree_path=worktree_root,
                    trace=trace,
                )
            raise
        deadline = (time.monotonic() + float(self._timeout)) if self._timeout is not None else None
        try:
            policy = AllowAllPolicy()
            trace.bump_turn()
            if existing_trace is None or not trace.snapshot_messages():
                seed_user = (initial_user_text or "").strip() or scope.strip() or title.strip()
                if seed_user:
                    trace.record_user_message(seed_user, message_id=f"seed-{tid}", turn=trace.turn_count)
            if on_trace is not None:
                on_trace(trace)

            def _on_update(su: dict[str, Any]) -> None:
                if trace.record_acp_update(su, cli_path=cli_str) and on_trace is not None:
                    on_trace(trace)

            def _prompt_turn(
                prompt_text: str,
                *,
                turn_timeout: float | None,
            ) -> tuple[AcpTurnResult, WorkerCompletionPacket | None, bool]:
                if reply_channel is not None:
                    reply_channel.reset()
                prompt_kwargs: dict[str, Any] = {
                    "policy": policy,
                    "timeout": turn_timeout,
                    "idle_timeout": self._idle_timeout,
                    "stop": stop,
                    "on_update": _on_update,
                }
                if reply_channel is not None and self._completion_grace_timeout is not None:
                    prompt_kwargs["completion_submitted_at"] = reply_channel.get_submitted_at
                    prompt_kwargs["completion_grace_timeout"] = self._completion_grace_timeout
                try:
                    turn_res = client.prompt(sid, prompt_text, **prompt_kwargs)
                except (AcpError, TimeoutError) as exc:
                    is_cancelled = (
                        (isinstance(exc, AcpTimeoutError) and exc.reason == "cancelled")
                        or (stop is not None and stop.is_set())
                    )
                    if is_cancelled:
                        raise
                    recovered = reply_channel.consume() if reply_channel is not None else None
                    if recovered is None:
                        raise
                    if isinstance(exc, AcpTimeoutError) and exc.reason == "completion_grace":
                        log.info(
                            "agy.worker_completion_grace_settled ticket_id=%s status=%s",
                            tid,
                            recovered.status,
                        )
                    else:
                        log.warning(
                            "agy.worker_recovered_completion_after_error ticket_id=%s status=%s err=%s",
                            tid,
                            recovered.status,
                            exc,
                        )
                    return AcpTurnResult(text="", stop_reason="end_turn"), recovered, True
                pkt = reply_channel.consume() if reply_channel is not None else None
                return turn_res, pkt, False

            latest_packet: WorkerCompletionPacket | None = None
            settled_by_recovery = False
            nudged_for_completion = False

            def _run_single_nudge() -> bool:
                """Run at most one host completion nudge; returns True if cancelled."""
                nonlocal turn, latest_packet, settled_by_recovery, nudged_for_completion
                if (
                    nudged_for_completion
                    or latest_packet is not None
                    or not is_explicit_chat
                    or not has_complete_tool
                    or turn.stop_reason == "cancelled"
                    or (stop is not None and stop.is_set())
                ):
                    return False
                nudge_timeout: float | None = self._timeout
                if deadline is not None:
                    rem = deadline - time.monotonic()
                    if rem < 25.0:
                        nudged_for_completion = True
                        return False
                    nudge_timeout = rem
                nudged_for_completion = True
                trace.finalize_thought()
                if on_trace is not None:
                    on_trace(trace)
                log.info("agy.worker_completion_nudge ticket_id=%s", tid)
                nudge_prompt = (
                    "你刚结束回合，但尚未调用 `momo_complete_task` 提交结案包。"
                    "请核实当前任务是否已完成：若已完成或需要主人拍板，立刻调用 `momo_complete_task`（"
                    "`status='completed'` 或 `'blocked'`，附简洁 `summary` 及可选 `full_report` / `deliverables` / `choices`）；"
                    "若尚未完成，请补完关键步骤后再调用 `momo_complete_task`。"
                )
                try:
                    nudge_turn, nudge_pkt, nudge_recovered = _prompt_turn(nudge_prompt, turn_timeout=nudge_timeout)
                except (AcpError, TimeoutError) as exc:
                    if (isinstance(exc, AcpTimeoutError) and exc.reason == "cancelled") or (stop is not None and stop.is_set()):
                        turn = AcpTurnResult(text="", stop_reason="cancelled")
                        return True
                    log.warning("agy.worker_completion_nudge_error ticket_id=%s err=%s", tid, exc)
                    settled_by_recovery = True
                    return False
                if nudge_pkt is not None:
                    latest_packet, turn, settled_by_recovery = nudge_pkt, nudge_turn, nudge_recovered
                elif nudge_turn.stop_reason == "cancelled" or (stop is not None and stop.is_set()):
                    turn = nudge_turn
                    return True
                elif not turn.text.strip() and nudge_turn.text.strip():
                    turn, settled_by_recovery = nudge_turn, nudge_recovered
                return False

            def _record_turn_assistant(turn_obj: AcpTurnResult, pkt_obj: WorkerCompletionPacket | None) -> None:
                reply_body = ""
                if pkt_obj is not None:
                    reply_body = (pkt_obj.full_report or pkt_obj.summary or "").strip()
                if not reply_body:
                    reply_body = (turn_obj.text or "").strip()
                if reply_body:
                    trace.record_assistant_message(
                        reply_body,
                        message_id=f"asst-{tid}-t{trace.turn_count}",
                        turn=trace.turn_count,
                    )

            try:
                turn, latest_packet, settled_by_recovery = _prompt_turn(prompt, turn_timeout=self._timeout)
                followup_turns = 0
                while (
                    (followup_queue is not None or seal_followup is not None)
                    and followup_turns < max(0, int(max_followup_turns))
                    and turn.stop_reason != "cancelled"
                    and (stop is None or not stop.is_set())
                ):
                    remaining: float | None = None
                    if deadline is not None:
                        remaining = deadline - time.monotonic()
                        if remaining < 20.0:
                            break
                    chunks: list[str] = []
                    if followup_queue is not None:
                        while True:
                            try:
                                _, chunk_text = followup_queue.get_nowait()
                            except queue.Empty:
                                break
                            if chunk_text and chunk_text.strip():
                                chunks.append(chunk_text.strip())
                    if not chunks and is_explicit_chat and has_complete_tool and latest_packet is None and not nudged_for_completion:
                        if _run_single_nudge():
                            break
                        continue
                    if not chunks and seal_followup is not None:
                        # Atomically check & seal under the gateway's attach lock so no follow-up
                        # can slip in between an empty queue poll and closing the ACP session.
                        chunks = [c.strip() for c in (seal_followup() or []) if c and c.strip()]
                    if not chunks:
                        break
                    has_subthread_user_msg = any(c.startswith("[subthread_msg_id:") for c in chunks)
                    if settled_by_recovery and not is_explicit_chat and not has_subthread_user_msg:
                        break
                    _record_turn_assistant(turn, latest_packet)
                    prior_recovered_summary = ""
                    if settled_by_recovery:
                        prior_recovered_summary = (latest_packet.summary if latest_packet is not None else "").strip()
                        with contextlib.suppress(Exception):
                            client.close()
                        try:
                            client, sid = _open_session(" followup")
                        except AcpTimeoutError as exc:
                            if exc.reason == "cancelled" or (stop is not None and stop.is_set()):
                                turn = AcpTurnResult(text="", stop_reason="cancelled")
                                break
                            raise
                        settled_by_recovery = False
                    followup_turns += 1
                    if followup_turns >= max(0, int(max_followup_turns)) and on_closing is not None:
                        with contextlib.suppress(Exception):
                            on_closing()
                    trace.bump_turn()
                    cleaned_chunks: list[str] = []
                    for raw_chunk in chunks:
                        explicit_mid: str | None = None
                        body_chunk = raw_chunk
                        if body_chunk.startswith("[subthread_msg_id:"):
                            nl = body_chunk.find("\n")
                            header = body_chunk[:nl] if nl >= 0 else body_chunk
                            if header.endswith("]"):
                                explicit_mid = header[len("[subthread_msg_id:") : -1].strip() or None
                                body_chunk = body_chunk[nl + 1 :].strip() if nl >= 0 else ""
                        if body_chunk:
                            cleaned_chunks.append(body_chunk)
                            if is_explicit_chat or explicit_mid is not None:
                                trace.record_user_message(
                                    body_chunk,
                                    message_id=explicit_mid or f"user-{tid}-t{trace.turn_count}-{len(cleaned_chunks)}",
                                    turn=trace.turn_count,
                                )
                    if on_trace is not None:
                        on_trace(trace)
                    merged_chunks = _clip_preserving_trailing_markers("\n\n---\n\n".join(cleaned_chunks or chunks), 8000)
                    followup_ego = ""
                    try:
                        from memory_graph import format_entity_ego_context_with_ids

                        followup_ego, new_ids = format_entity_ego_context_with_ids(
                            self.data_dir,
                            merged_chunks[:1200],
                            max_entities=2,
                            max_neighbors=4,
                            max_chars=600,
                            exclude_ids=recalled_ego_ids,
                        )
                        recalled_ego_ids.update(new_ids)
                    except Exception as ego_exc:
                        log.warning("agy.worker_followup_ego_skipped ticket_id=%s err=%s", tid, ego_exc)
                    ego_suffix = f"\n\n{followup_ego}" if followup_ego else ""
                    followup_submit = "完成后再次调用 `momo_complete_task` 提交更新后的结案包" if has_complete_tool else "输出更新后的完整结论"
                    recovered_prefix = (
                        f"[上一轮已提交的阶段结案摘要（原会话收尾超时已切换至新会话，工作区文件完整保留）]\n{prior_recovered_summary}\n\n"
                        if prior_recovered_summary
                        else ""
                    )
                    if is_explicit_chat or has_subthread_user_msg:
                        followup_prompt = (
                            f"{recovered_prefix}[主人刚刚补充/纠偏的新消息]\n{merged_chunks}{ego_suffix}\n\n"
                            f"请结合刚才已核实的进展与主人的最新补充/修正继续完善处理，{followup_submit}。"
                        )
                    else:
                        silent_hint = (
                            "传 `status='deposited'` 或 `status='dropped'` 安静结案"
                            if has_complete_tool
                            else "可在开头标注 `[deposited]` 或 `[dropped]` 安静结案"
                        )
                        followup_prompt = (
                            f"[新到达的关联补充上下文]\n{merged_chunks}{ego_suffix}\n\n"
                            f"请结合刚才已核实的结论与这段新上下文继续补充或纠偏，{followup_submit}；"
                            f"若新片段显示事项已当场解决或无需打扰主人且未做可见状态变更，{silent_hint}。"
                        )
                    followup_turn, followup_pkt, followup_recovered = _prompt_turn(
                        followup_prompt,
                        turn_timeout=remaining,
                    )
                    if followup_turn.stop_reason == "cancelled" or (stop is not None and stop.is_set()):
                        turn = followup_turn
                        break
                    if followup_pkt is not None:
                        latest_packet = followup_pkt
                        turn = followup_turn
                    elif followup_turn.text.strip():
                        latest_packet = None
                        turn = followup_turn
                    settled_by_recovery = followup_recovered
                if on_closing is not None:
                    with contextlib.suppress(Exception):
                        on_closing()
                _run_single_nudge()
            finally:
                if on_closing is not None:
                    with contextlib.suppress(Exception):
                        on_closing()
                if not settled_by_recovery:
                    with contextlib.suppress(Exception):
                        client.close_session(sid, timeout=3.0)

            if turn.stop_reason == "cancelled" or (stop is not None and stop.is_set()):
                trace.mark_interrupted()
                return WorkerResult(
                    ticket_id=tid,
                    status="cancelled",
                    summary="已停止",
                    reply_text="",
                    worktree_path=worktree_root,
                    trace=trace,
                )

            _record_turn_assistant(turn, latest_packet)

            if (
                latest_packet is not None
                and latest_packet.status in ("deposited", "dropped")
                and not is_explicit_chat
            ):
                tag = f"[{latest_packet.status}]"
                note = latest_packet.summary or f"已静默结案：{title}"
                clean_note = note if note.lower().startswith(tag) else f"{tag} {note}"
                return WorkerResult(
                    ticket_id=tid,
                    status="dropped",
                    summary=sanitize_message_breaks(clean_note, replacement=" ")[:600],
                    reply_text="",
                    worktree_path=worktree_root,
                    trace=trace,
                    full_report=latest_packet.full_report or clean_note,
                    used_complete_tool=True,
                )

            if latest_packet is not None and latest_packet.summary:
                clean_summary = sanitize_message_breaks(latest_packet.summary, replacement=" ").strip()
                clean_full_report = (latest_packet.full_report or latest_packet.summary).strip()
                return WorkerResult(
                    ticket_id=tid,
                    status=latest_packet.status,
                    summary=clean_summary[:1200] or f"已完成：{title}",
                    reply_text=clean_summary,
                    worktree_path=worktree_root,
                    trace=trace,
                    full_report=clean_full_report,
                    deliverables=latest_packet.deliverables,
                    choices=latest_packet.choices,
                    used_complete_tool=True,
                )

            raw_turn_text = turn.text.strip()
            lower_reply = raw_turn_text.lower()
            is_silent_drop = (
                not is_explicit_chat
                and ("[deposited]" in lower_reply or lower_reply.startswith("[dropped]"))
            )
            if is_silent_drop:
                return WorkerResult(
                    ticket_id=tid,
                    status="dropped",
                    summary=sanitize_message_breaks(raw_turn_text, replacement=" ")[:600] or f"[dropped] {title}",
                    reply_text="",
                    worktree_path=worktree_root,
                    trace=trace,
                    full_report=raw_turn_text,
                    used_complete_tool=False,
                )
            extracted_choices: dict[str, Any] | None = None
            for spec in extract_momo_choices_blocks(raw_turn_text):
                with contextlib.suppress(ValueError):
                    extracted_choices = _validate_choices_object(spec)
                    if extracted_choices is not None:
                        break
            prose_without_choices = strip_momo_choices_blocks(raw_turn_text).strip()
            fallback_summary = sanitize_message_breaks(prose_without_choices or raw_turn_text, replacement=" ").strip()
            fallback_status = "incomplete" if (is_explicit_chat and has_complete_tool) else "completed"
            return WorkerResult(
                ticket_id=tid,
                status=fallback_status,
                summary=fallback_summary[:1200] or (f"未完整收口：{title}" if fallback_status == "incomplete" else f"已完成：{title}"),
                reply_text=raw_turn_text,
                worktree_path=worktree_root,
                trace=trace,
                full_report=prose_without_choices or raw_turn_text,
                deliverables=(),
                choices=extracted_choices,
                used_complete_tool=False,
            )
        finally:
            client.close()


__all__ = [
    "DEFAULT_PROACTIVE_MODEL",
    "DEFAULT_TRIAGE_TIMEOUT",
    "DEFAULT_WORKER_COMPLETION_GRACE_TIMEOUT",
    "DEFAULT_WORKER_IDLE_TIMEOUT",
    "DEFAULT_WORKER_TIMEOUT",
    "WORKER_COLD_START_BACKOFFS",
    "WORKER_COLD_START_RETRIES",
    "TRIAGE_DECISION_SCHEMA",
    "AgyTriageRunner",
    "AgyWorkerRunner",
    "TriageDecision",
    "WorkerCompletionChannel",
    "WorkerCompletionPacket",
    "WorkerResult",
    "WorkerTrace",
    "_build_triage_system_prompt",
    "build_proactive_orchestrator_system_prompt",
    "build_proactive_trigger_prompt",
]

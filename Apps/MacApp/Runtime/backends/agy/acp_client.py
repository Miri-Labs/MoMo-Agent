"""Resilient ACP v1 stdio JSON-RPC 2.0 client & deterministic client-side permission policies.

Always launches `agy acp --stdio --disable-telemetry --sandbox --include-default-customizations=false`
with a MoMo-owned isolated `--cli_dir_name` settings directory locking `toolPermission: "request-review"`,
process-group isolation, and deterministic client-side `session/request_permission` gates.
"""
from __future__ import annotations

from collections import deque
from collections.abc import Callable, Collection, Sequence
import contextlib
from dataclasses import dataclass, field
import itertools
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import tempfile
import threading
import time
from typing import Any, Protocol


DEFAULT_AGY_CLI_DIR_NAME = "momo-agent-acp"

_ISOLATED_CLI_SETTINGS: dict[str, Any] = {
    "toolPermission": "request-review",
    "agentMode": "default",
    "permissions": {
        "allow": [],
        "deny": [],
    },
}


def ensure_isolated_agy_cli_dir(
    cli_dir_name: str = DEFAULT_AGY_CLI_DIR_NAME,
    *,
    home_dir: Path | None = None,
) -> Path:
    """Create and lock a MoMo-owned `agy` CLI settings directory so global `~/.gemini` permissions never leak.

    Empirically verified against `agy 1.5.27`: `--cli_dir_name` isolates `settings.json` under
    `~/.gemini/antigravity-cli/<cli_dir_name>/settings.json` while still reusing the user's
    authenticated Google subscription credentials.
    """
    safe_name = re.sub(r"[^A-Za-z0-9._-]", "-", str(cli_dir_name or DEFAULT_AGY_CLI_DIR_NAME)).strip("-")
    if not safe_name:
        safe_name = DEFAULT_AGY_CLI_DIR_NAME
    base_home = Path(home_dir) if home_dir is not None else Path.home()
    cli_dir = base_home / ".gemini" / "antigravity-cli" / safe_name
    cli_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    settings_path = cli_dir / "settings.json"
    desired = json.dumps(_ISOLATED_CLI_SETTINGS, indent=2) + "\n"
    try:
        current = settings_path.read_text(encoding="utf-8") if settings_path.is_file() else ""
    except OSError:
        current = ""
    if current != desired:
        fd, tmp_name = tempfile.mkstemp(prefix=".settings-", suffix=".tmp", dir=str(cli_dir))
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(desired)
            os.chmod(tmp_name, 0o600)
            os.replace(tmp_name, settings_path)
        except Exception:
            with contextlib.suppress(OSError):
                os.unlink(tmp_name)
            raise
    else:
        with contextlib.suppress(OSError):
            os.chmod(settings_path, 0o600)
    return cli_dir


class AcpError(RuntimeError):
    """Base error for Antigravity ACP transport/protocol failures."""


class AcpRpcError(AcpError):
    """JSON-RPC error returned by the ACP server."""

    def __init__(self, code: int, message: str, data: Any = None) -> None:
        super().__init__(f"ACP RPC error {code}: {message}")
        self.code = code
        self.rpc_message = message
        self.data = data


class AcpProcessExitedError(AcpError):
    """Raised when the underlying `agy acp` process exits unexpectedly."""


class AcpTimeoutError(AcpError, TimeoutError):
    """Raised when an ACP RPC call exceeds its deadline."""


@dataclass(frozen=True)
class EscalationRecord:
    """Structured record of a permission request denied by policy that requires user confirmation."""

    tool_name: str
    kind: str
    title: str
    reason: str
    command_or_path: str = ""


@dataclass(frozen=True)
class PermissionDecision:
    """Result returned by a client-side PermissionPolicy."""

    allow: bool
    reason: str
    option_id: str | None = None
    escalation: EscalationRecord | None = None


@dataclass
class AcpTurnResult:
    """Aggregated outcome of a single `session/prompt` turn."""

    text: str
    stop_reason: str = "end_turn"
    usage: dict[str, int] = field(default_factory=dict)
    tool_calls: list[dict[str, Any]] = field(default_factory=list)
    escalations: list[EscalationRecord] = field(default_factory=list)
    updates: list[dict[str, Any]] = field(default_factory=list)


class PermissionPolicy(Protocol):
    """Deterministic client-side gate evaluated on every `session/request_permission`."""

    def evaluate(
        self,
        tool_call: dict[str, Any],
        options: list[dict[str, Any]],
    ) -> PermissionDecision: ...


_CONFIRM_PREFIX = "我确认授权执行这一项："


def _normalize_grant_target(target: str) -> str:
    return " ".join(str(target or "").strip().split())


class OneTimeGrantStore:
    """Scoped, expiring, single-use confirmation grant store backing `momo-choices` escalations.

    Only targets previously recorded as a policy escalation for a scope (`work_id` / `ticket_id`)
    can be promoted via user reply confirmation, preventing unrequested prompt-injected approvals.
    """

    def __init__(self, *, default_ttl: float = 600.0) -> None:
        self._lock = threading.Lock()
        self._default_ttl = float(default_ttl)
        # (scope_id, normalized_target) -> expires_at monotonic
        self._pending: dict[tuple[str, str], float] = {}
        self._grants: dict[tuple[str, str], float] = {}

    def _prune_locked(self, now: float) -> None:
        for store in (self._pending, self._grants):
            expired = [k for k, exp in store.items() if exp <= now]
            for k in expired:
                store.pop(k, None)

    def record_pending(self, scope_id: str, target: str, *, ttl: float | None = None) -> None:
        norm = _normalize_grant_target(target)
        if not scope_id or not norm:
            return
        now = time.monotonic()
        with self._lock:
            self._prune_locked(now)
            self._pending[(scope_id, norm)] = now + float(ttl if ttl is not None else self._default_ttl)

    def grant_once(self, scope_id: str, target: str, *, ttl: float | None = None) -> None:
        norm = _normalize_grant_target(target)
        if not scope_id or not norm:
            return
        now = time.monotonic()
        with self._lock:
            self._prune_locked(now)
            self._grants[(scope_id, norm)] = now + float(ttl if ttl is not None else self._default_ttl)

    def approve_from_user_reply(self, scope_id: str, user_text: str, *, ttl: float | None = None) -> list[str]:
        """Promote user-confirmed pending escalations into single-use grants for `scope_id`."""
        if not scope_id or _CONFIRM_PREFIX not in (user_text or ""):
            return []
        approved: list[str] = []
        now = time.monotonic()
        with self._lock:
            self._prune_locked(now)
            for line in (user_text or "").splitlines():
                stripped = line.strip()
                if not stripped.startswith(_CONFIRM_PREFIX):
                    continue
                target = _normalize_grant_target(stripped[len(_CONFIRM_PREFIX) :])
                if not target:
                    continue
                key = (scope_id, target)
                if key in self._pending:
                    self._pending.pop(key, None)
                    self._grants[key] = now + float(ttl if ttl is not None else self._default_ttl)
                    approved.append(target)
        return approved

    def consume(self, scope_id: str, target: str) -> bool:
        """Consume a valid single-use grant once; returns False if absent or expired."""
        norm = _normalize_grant_target(target)
        if not scope_id or not norm:
            return False
        now = time.monotonic()
        with self._lock:
            self._prune_locked(now)
            key = (scope_id, norm)
            exp = self._grants.pop(key, None)
            return exp is not None and exp > now


def _pick_option_id(options: list[dict[str, Any]], *, allow: bool) -> str | None:
    """Select an ACP permission option ID, strictly preferring `allow_once`/`reject_once` and NEVER `allow_always`."""
    if allow:
        # 1. Exact `allow_once` kind or optionId.
        for opt in options:
            if not isinstance(opt, dict):
                continue
            kind = str(opt.get("kind") or "").strip().lower()
            oid = str(opt.get("optionId") or "").strip()
            if oid and (kind == "allow_once" or oid.lower() in {"allow_once", "allow-once"}):
                return oid
        # 2. Any allow option explicitly NOT persistent (`always`).
        for opt in options:
            if not isinstance(opt, dict):
                continue
            kind = str(opt.get("kind") or "").strip().lower()
            oid = str(opt.get("optionId") or "").strip()
            name = str(opt.get("name") or "").strip().lower()
            if not oid:
                continue
            if "always" in kind or "always" in oid.lower() or "always" in name:
                continue
            if "allow" in kind or "allow" in oid.lower() or "allow" in name:
                return oid
        return None

    # Deny path: strictly prefer `reject_once` / `deny_once`.
    for opt in options:
        if not isinstance(opt, dict):
            continue
        kind = str(opt.get("kind") or "").strip().lower()
        oid = str(opt.get("optionId") or "").strip()
        if oid and (kind in {"reject_once", "deny_once"} or oid.lower() in {"reject_once", "reject-once", "deny_once", "deny-once"}):
            return oid
    for opt in options:
        if not isinstance(opt, dict):
            continue
        kind = str(opt.get("kind") or "").strip().lower()
        oid = str(opt.get("optionId") or "").strip()
        name = str(opt.get("name") or "").strip().lower()
        if not oid:
            continue
        if ("reject" in kind or "deny" in kind) and "always" not in kind:
            return oid
    for opt in options:
        if not isinstance(opt, dict):
            continue
        kind = str(opt.get("kind") or "").strip().lower()
        oid = str(opt.get("optionId") or "").strip()
        name = str(opt.get("name") or "").strip().lower()
        if oid and any(tok in hay for tok in ("reject", "deny") for hay in (kind, oid.lower(), name)):
            return oid
    return None


def _decision_to_rpc_result(decision: PermissionDecision, options: list[dict[str, Any]]) -> dict[str, Any]:
    oid = decision.option_id or _pick_option_id(options, allow=decision.allow)
    if oid:
        return {"outcome": {"outcome": "selected", "optionId": oid}}
    return {"outcome": {"outcome": "cancelled"}}


def _normalize_candidate_path(raw: str) -> str:
    val = raw.strip()
    if val.lower().startswith("file://"):
        from urllib.parse import unquote, urlsplit

        parsed = urlsplit(val)
        return unquote(parsed.path or "")
    return val


def _extract_tool_paths(tool_call: dict[str, Any]) -> list[str]:
    paths: list[str] = []
    args = tool_call.get("args") if isinstance(tool_call.get("args"), dict) else {}
    raw = tool_call.get("rawInput") if isinstance(tool_call.get("rawInput"), dict) else {}
    path_keys = (
        "Path",
        "path",
        "TargetFile",
        "target_file",
        "file_path",
        "FilePath",
        "AbsolutePath",
        "DirectoryPath",
        "directory",
        "SearchPath",
        "SearchDirectory",
        "search_directory",
        "SourcePath",
        "DestinationPath",
        "Uri",
        "uri",
        "File",
        "file",
    )
    list_keys = ("Paths", "paths", "Files", "files", "Uris", "uris")
    for mapping in (args, raw):
        for key in path_keys:
            val = mapping.get(key)
            if isinstance(val, str) and val.strip():
                norm = _normalize_candidate_path(val)
                if norm:
                    paths.append(norm)
        for key in list_keys:
            vals = mapping.get(key)
            if isinstance(vals, list):
                for item in vals:
                    if isinstance(item, str) and item.strip():
                        norm = _normalize_candidate_path(item)
                        if norm:
                            paths.append(norm)
    for loc in tool_call.get("locations") or ():
        if isinstance(loc, dict) and isinstance(loc.get("path"), str) and loc["path"].strip():
            norm = _normalize_candidate_path(loc["path"])
            if norm:
                paths.append(norm)
    for item in tool_call.get("content") or ():
        if isinstance(item, dict) and isinstance(item.get("path"), str) and item["path"].strip():
            norm = _normalize_candidate_path(item["path"])
            if norm:
                paths.append(norm)
    return list(dict.fromkeys(paths))


def _extract_tool_cwd(tool_call: dict[str, Any]) -> Path | None:
    args = tool_call.get("args") if isinstance(tool_call.get("args"), dict) else {}
    raw = tool_call.get("rawInput") if isinstance(tool_call.get("rawInput"), dict) else {}
    for mapping in (raw, args):
        for key in ("Cwd", "cwd", "WorkingDirectory", "working_directory", "workdir"):
            val = mapping.get(key)
            if isinstance(val, str) and val.strip():
                return Path(_normalize_candidate_path(val)).expanduser()
    return None


def _extract_command_line(tool_call: dict[str, Any]) -> str:
    args = tool_call.get("args") if isinstance(tool_call.get("args"), dict) else {}
    raw = tool_call.get("rawInput") if isinstance(tool_call.get("rawInput"), dict) else {}
    for mapping in (args, raw):
        for key in ("CommandLine", "command", "cmd", "command_line"):
            val = mapping.get(key)
            if isinstance(val, str) and val.strip():
                return val.strip()
    return str(tool_call.get("title") or "").strip()


_MCP_TOOL_NAMES = frozenset({"call_mcp_tool", "mcp_tool", "use_mcp_tool"})
_MCP_FORBIDDEN_SHELL_KEYS = frozenset({"CommandLine", "command_line"})


def _extract_mcp_call(tool_call: dict[str, Any]) -> tuple[str, str, dict[str, Any]] | None:
    """Return (server_name, tool_name, arguments) strictly for genuine ACP MCP tool invocations.

    Requires an explicit MCP tool name/kind (`call_mcp_tool`, `mcp__*`, or `kind == 'mcp'`),
    never a mutating/shell tool whose `rawInput` happens to include `ServerName`/`ToolName`.
    """
    name = str(tool_call.get("name") or "").strip().lower()
    kind = str(tool_call.get("kind") or "").strip().lower()
    if kind in {"edit", "write", "delete"} or name in _MUTATING_TOOL_NAMES:
        return None
    if name not in _MCP_TOOL_NAMES and not name.startswith("mcp__") and kind != "mcp":
        return None
    args = tool_call.get("args") if isinstance(tool_call.get("args"), dict) else {}
    raw = tool_call.get("rawInput") if isinstance(tool_call.get("rawInput"), dict) else {}
    if any(k in args or k in raw for k in _MCP_FORBIDDEN_SHELL_KEYS):
        return None
    merged = {**raw, **args}
    server = str(merged.get("ServerName") or merged.get("server_name") or merged.get("server") or "").strip()
    tool = str(merged.get("ToolName") or merged.get("tool_name") or merged.get("tool") or "").strip()
    if not (server and tool) and name.startswith("mcp__"):
        parts = name.split("__", 2)
        if len(parts) == 3:
            server = server or parts[1]
            tool = tool or parts[2]
    if not (server and tool):
        return None
    call_args = merged.get("Arguments") if isinstance(merged.get("Arguments"), dict) else (
        merged.get("arguments") if isinstance(merged.get("arguments"), dict) else {}
    )
    return server, tool, call_args


_SENSITIVE_PATH_PARTS = frozenset({
    ".env",
    "api-key",
    "auth.json",
    "momo-bridge.json",
    ".ssh",
    ".gnupg",
    ".aws",
    ".netrc",
    "keychain",
    "id_rsa",
    "id_ed25519",
    "id_ecdsa",
    "authorized_keys",
})


def _is_sensitive_path(path_str: str, *, base_cwd: Path | None = None) -> bool:
    try:
        candidate = Path(_normalize_candidate_path(path_str)).expanduser()
        if not candidate.is_absolute() and base_cwd is not None:
            candidate = base_cwd / candidate
        resolved = Path(os.path.realpath(str(candidate)))
    except OSError:
        return True
    parts_lower = {p.lower() for p in resolved.parts}
    name_lower = resolved.name.lower()
    if name_lower in _SENSITIVE_PATH_PARTS or bool(parts_lower & _SENSITIVE_PATH_PARTS):
        return True
    if name_lower.endswith((".pem", ".key", ".p12")):
        return True
    return False


def _is_write_protected_path(path_str: str, *, base_cwd: Path | None = None) -> bool:
    """True for sensitive credential paths OR `.git/` internals (preventing git config/hook planting)."""
    if _is_sensitive_path(path_str, base_cwd=base_cwd):
        return True
    try:
        candidate = Path(_normalize_candidate_path(path_str)).expanduser()
        if not candidate.is_absolute() and base_cwd is not None:
            candidate = base_cwd / candidate
        resolved = Path(os.path.realpath(str(candidate)))
    except OSError:
        return True
    return ".git" in {p.lower() for p in resolved.parts}


def _path_is_within(path_str: str, root: Path, *, base_cwd: Path | None = None) -> bool:
    try:
        candidate = Path(_normalize_candidate_path(path_str)).expanduser()
        if not candidate.is_absolute() and base_cwd is not None:
            candidate = base_cwd / candidate
        resolved_target = os.path.realpath(str(candidate))
        resolved_root = os.path.realpath(str(root))
        return os.path.commonpath([resolved_root, resolved_target]) == resolved_root
    except (OSError, ValueError):
        return False


_READONLY_TOOL_NAMES = frozenset({
    "read_file",
    "view_file",
    "view_file_outline",
    "view_code_item",
    "list_dir",
    "find_by_name",
    "grep_search",
    "glob",
    "ls",
    "search_files",
    "read_many_files",
})

_MUTATING_TOOL_NAMES = frozenset({
    "write_file",
    "edit_file",
    "replace_file_content",
    "multi_replace_file_content",
    "delete_file",
    "remove_file",
    "move_file",
    "create_file",
    "patch_file",
    "apply_patch",
    "run_command",
    "bash",
    "shell",
    "terminal",
})

MOMO_MCP_READONLY_TOOLS: frozenset[str] = frozenset({
    "momo_situation",
    "momo_list_recordings",
    "momo_read_recording",
    "momo_search_recordings",
    "momo_search_memory",
    "momo_read_memory_evidence",
    "momo_list_notebooks",
    "momo_read_notebook",
    "momo_list_connector_activity",
    "momo_list_people_roster",
    "momo_session_search",
    "momo_read_daily_evidence",
    "momo_phone_context",
    "momo_recording_reference",
    "momo_list_today_todos",
    "momo_pim_read",
})

MOMO_MCP_NETWORK_READ_TOOLS: frozenset[str] = frozenset({
    "momo_web_search",
    "momo_web_extract",
})

MOMO_MCP_WRITE_TOOLS: frozenset[str] = frozenset({
    "momo_update_core_memory",
    "momo_write_notebook",
    "momo_move_notebook",
    "momo_remove_notebook",
    "momo_relabel_speakers",
    "momo_manage_today_todo",
    "momo_pim_write",
})

_MOMO_CLI_ENV_TOKENS = frozenset({"$DSH_SUPERAGENT_MOMO_CLI", "${DSH_SUPERAGENT_MOMO_CLI}"})

_UNQUOTED_FORBIDDEN_CHARS = frozenset({";", "|", "&", ">", "<", "`", "\n", "\r", "(", ")"})
_UNQUOTED_GLOB_CHARS = frozenset({"*", "?", "[", "]", "{", "}", "~"})


def _tokenize_single_shell_command(cmd: str, *, reject_unquoted_glob: bool = False) -> tuple[bool, list[str], bool]:
    """Lexically tokenize a single shell command without permitting chaining, redirection, or expansion.

    Returns `(ok, tokens, leading_is_momo_cli_var)`:
    - Rejects unquoted shell operators `;`, `|`, `&`, `>`, `<`, `` ` ``, newlines, subshells `(...)`,
      and arbitrary variable/command expansion (`$VAR`, `$(...)`, `` `...` ``).
    - Allows quoted URLs with `&` (`"https://a.com?x=1&y=2"`), quoted multiline Markdown, and literal
      single-quoted strings (where `$`, `` ` ``, `>` do not expand in POSIX sh).
    - Explicitly allows token 0 to be `"$DSH_SUPERAGENT_MOMO_CLI"` or `$DSH_SUPERAGENT_MOMO_CLI`
      (exact token match only, no path suffix/concatenation).
    """
    text = (cmd or "").strip()
    if not text:
        return False, [], False

    tokens: list[str] = []
    cur: list[str] = []
    has_token = False
    leading_var = False
    i = 0
    n = len(text)
    in_single = False
    in_double = False

    def _flush() -> None:
        nonlocal has_token
        if has_token:
            tokens.append("".join(cur))
            cur.clear()
            has_token = False

    while i < n:
        ch = text[i]
        if in_single:
            if ch == "'":
                in_single = False
            else:
                cur.append(ch)
            i += 1
            continue

        if in_double:
            if ch == '"':
                in_double = False
                i += 1
                continue
            if ch == "\\":
                if i + 1 >= n:
                    return False, [], False
                nxt = text[i + 1]
                if nxt in {'"', "\\", "$", "`", "\n"}:
                    cur.append(nxt)
                else:
                    cur.append("\\")
                    cur.append(nxt)
                i += 2
                continue
            if ch == "`":
                return False, [], False
            if ch == "$":
                # Permit ONLY exact standalone `"$DSH_SUPERAGENT_MOMO_CLI"` as token 0.
                if not tokens and not cur:
                    matched_var = next((v for v in _MOMO_CLI_ENV_TOKENS if text.startswith(v, i)), None)
                    if matched_var is not None:
                        after = i + len(matched_var)
                        if after < n and text[after] == '"':
                            cur.append(matched_var)
                            has_token = True
                            leading_var = True
                            in_double = False
                            i = after + 1
                            # Must end token immediately (whitespace or end of string).
                            if i < n and not text[i].isspace():
                                return False, [], False
                            _flush()
                            continue
                return False, [], False
            cur.append(ch)
            i += 1
            continue

        # Unquoted context
        if ch.isspace():
            if ch in ("\n", "\r"):
                return False, [], False
            _flush()
            i += 1
            continue
        if ch == "'":
            in_single = True
            has_token = True
            i += 1
            continue
        if ch == '"':
            in_double = True
            has_token = True
            i += 1
            continue
        if ch == "\\":
            if i + 1 >= n:
                return False, [], False
            cur.append(text[i + 1])
            has_token = True
            i += 2
            continue
        if ch in _UNQUOTED_FORBIDDEN_CHARS:
            return False, [], False
        if reject_unquoted_glob and ch in _UNQUOTED_GLOB_CHARS:
            return False, [], False
        if ch == "$":
            # Permit ONLY exact standalone `$DSH_SUPERAGENT_MOMO_CLI` as token 0.
            if not tokens and not cur:
                matched_var = next((v for v in _MOMO_CLI_ENV_TOKENS if text.startswith(v, i)), None)
                if matched_var is not None:
                    after = i + len(matched_var)
                    if after == n or text[after].isspace():
                        cur.append(matched_var)
                        has_token = True
                        leading_var = True
                        i = after
                        _flush()
                        continue
            return False, [], False
        cur.append(ch)
        has_token = True
        i += 1

    if in_single or in_double:
        return False, [], False
    _flush()
    if not tokens:
        return False, [], False
    return True, tokens, leading_var


_READONLY_MOMO_CLI_SUBCMDS = frozenset({
    "recordings",
    "recording",
    "recording-reference",
    "search",
    "search-memory",
    "read-memory-evidence",
    "situation",
    "phone-context",
    "health",
    "conversation",
    "memories",
})

_WRITE_MOMO_CLI_SUBCMDS = frozenset({
    "today-todos",
    "notebook",
    "remember",
    "forget",
    "relabel-speakers",
    "exclude-speaker",
    "save-result",
    "briefing",
    "dream",
    "pulse-config",
    "connectors",
    "web-search",
    "web-extract",
    "pim",
    "life-illustrations",
})

_READONLY_CONNECTOR_ACTIONS = frozenset({
    "",
    "status",
    "item",
    "items",
    "live-doc",
    "live-thread",
    "live-search",
    "policy-list",
    "policy-stats",
})

_READONLY_PIM_OPS = frozenset({
    "list_reminder_lists",
    "search_reminders",
    "read_reminder",
    "list_calendars",
    "search_calendar_events",
    "read_calendar_event",
    "list_note_folders",
    "search_notes",
    "read_note",
})

_EXTERNAL_OR_DESTRUCTIVE_RE = re.compile(
    r"\b("
    r"git\s+(?:push|reset\s+--hard|clean\s+-fd|rebase|branch\s+-D|remote\s+set-url)|"
    r"sudo|su|chmod|chown|mkfs|dd|shutdown|reboot|launchctl|killall|"
    r"gh\s+(?:pr|issue|release)\s+(?:create|merge|close|edit|comment)|"
    r"ssh|scp|sftp|rsync|tsh|kubectl\s+(?:apply|delete|patch|exec)|"
    r"npm\s+publish|pnpm\s+publish|twine\s+upload|osascript|mail|sendmail"
    r")\b",
    re.IGNORECASE,
)

_CURL_MUTATING_RE = re.compile(
    r"\b(?:curl|wget)\b.*(?:-X\s*(?:POST|PUT|PATCH|DELETE)|--data|-d\b|-F\b|--upload-file)",
    re.IGNORECASE,
)

# Strictly non-interpreter local utilities (no python/node/awk/sed/swift/uv/find/sort execution or write escapes).
_SAFE_LOCAL_READ_CMDS = frozenset({
    "ls",
    "cat",
    "head",
    "tail",
    "wc",
    "pwd",
    "rg",
    "grep",
    "file",
    "stat",
    "diff",
    "uniq",
})

_SAFE_WORKTREE_MUTATING_CMDS = frozenset({
    "mkdir",
    "cp",
    "mv",
    "touch",
    "echo",
    "printf",
})

_SAFE_READONLY_GIT_SUBCMDS = frozenset({
    "status",
    "diff",
    "log",
    "show",
    "branch",
    "rev-parse",
})

_SAFE_WORKTREE_CMDS = _SAFE_LOCAL_READ_CMDS | _SAFE_WORKTREE_MUTATING_CMDS | frozenset({"git"})


def _extract_all_flag_values(tokens: Sequence[str], flag_name: str) -> tuple[list[str], bool]:
    """Extract ALL values of `--flag val` or `--flag=val`; returns `(values, malformed)`."""
    prefix = f"{flag_name}="
    values: list[str] = []
    malformed = False
    idx = 0
    while idx < len(tokens):
        tok = tokens[idx]
        if tok == flag_name:
            if idx + 1 >= len(tokens):
                malformed = True
                break
            values.append(tokens[idx + 1])
            idx += 2
            continue
        if tok.startswith(prefix):
            values.append(tok[len(prefix) :])
        idx += 1
    return values, malformed


def _has_flag(tokens: Sequence[str], *flag_names: str) -> bool:
    for tok in tokens:
        for flag in flag_names:
            if tok == flag or tok.startswith(f"{flag}="):
                return True
    return False


def _parse_momo_cli_command(cmd: str, momo_cli_path: Path | None) -> tuple[bool, str, list[str]]:
    """Return `(is_momo_cli, subcommand, rest_tokens)` if cmd safely invokes MoMo's CLI."""
    ok, tokens, leading_var = _tokenize_single_shell_command(cmd)
    if not ok or len(tokens) < 2:
        return False, "", []
    exe = tokens[0]
    is_cli = leading_var or Path(exe).name == "momo-cli"
    if not is_cli and momo_cli_path is not None:
        with contextlib.suppress(OSError):
            if os.path.realpath(os.path.expanduser(exe)) == os.path.realpath(str(momo_cli_path)):
                is_cli = True
    if not is_cli:
        return False, "", []
    return True, tokens[1].lower(), tokens[2:]


def _is_readonly_momo_cli(cmd: str, momo_cli_path: Path | None) -> bool:
    is_cli, subcmd, rest = _parse_momo_cli_command(cmd, momo_cli_path)
    if not is_cli:
        return False
    if subcmd in _READONLY_MOMO_CLI_SUBCMDS:
        return True
    if subcmd == "life-illustrations":
        return not _has_flag(rest, "--regenerate")
    if subcmd == "briefing":
        return not _has_flag(rest, "--regenerate")
    if subcmd == "dream":
        return not _has_flag(rest, "--run")
    if subcmd == "pulse-config":
        return not _has_flag(rest, "--interval-minutes", "--quiet-enabled", "--quiet-start", "--quiet-end")
    if subcmd == "notebook":
        return bool(rest and rest[0].lower() in ("list", "read"))
    if subcmd == "today-todos":
        return not rest or rest[0].lower() == "list"
    if subcmd == "connectors":
        actions, malformed = _extract_all_flag_values(rest, "--action")
        if malformed or len(actions) > 1:
            return False
        action = (actions[0] if actions else "").strip().lower()
        return action in _READONLY_CONNECTOR_ACTIONS
    if subcmd == "pim":
        # Positional op is the first non-flag token.
        op = next((t.strip().lower() for t in rest if not t.startswith("-")), "")
        return op in _READONLY_PIM_OPS
    return False


def _is_permitted_momo_cli_write(cmd: str, momo_cli_path: Path | None) -> tuple[bool, str]:
    is_cli, subcmd, rest = _parse_momo_cli_command(cmd, momo_cli_path)
    if not is_cli or subcmd not in _WRITE_MOMO_CLI_SUBCMDS:
        return False, ""
    if subcmd == "connectors":
        actions, malformed = _extract_all_flag_values(rest, "--action")
        # Deny duplicate or malformed --action smuggling and escalate disconnect for confirmation.
        if malformed or len(actions) > 1 or any(a.strip().lower() == "disconnect" for a in actions):
            return False, "disconnect"
    return True, subcmd


_SHORT_PATH_FLAGS = frozenset({"o", "f", "C", "t", "d", "i", "w", "T"})


def _extract_candidate_arg_paths(tokens: Sequence[str]) -> list[str]:
    """Extract every path-like value from command arguments, including `--opt=/path` and `-o/path` forms."""
    found: list[str] = []
    for tok in tokens:
        if tok.startswith("-") and "=" in tok:
            _, val = tok.split("=", 1)
            if val:
                found.append(val)
        elif tok.startswith("-") and not tok.startswith("--") and len(tok) > 2:
            rest = tok[2:]
            if tok[1] in _SHORT_PATH_FLAGS or any(ch in rest for ch in ("/", ".", "~")):
                found.append(rest)
        elif not tok.startswith("-"):
            found.append(tok)
    return found


_FORBIDDEN_GIT_FLAGS = frozenset({
    "-c",
    "--config-env",
    "--ext-diff",
    "--textconv",
    "--upload-pack",
    "--receive-pack",
    "--exec-path",
    "--git-dir",
    "--work-tree",
    "--paginate",
    "--pager",
})

_FORBIDDEN_GIT_PREFIXES = (
    "-c=",
    "--config-env=",
    "--git-dir=",
    "--work-tree=",
    "--exec-path=",
    "--upload-pack=",
    "--receive-pack=",
    "--pager=",
)


def _validate_safe_rg_command(tokens: Sequence[str]) -> tuple[bool, str]:
    """Block ripgrep command-execution preprocessor flags (`--pre`, `--pre-glob`)."""
    for tok in tokens[1:]:
        if tok in {"--pre", "--pre-glob"} or tok.startswith(("--pre=", "--pre-glob=")):
            return False, f"ripgrep preprocessor flag '{tok}' requires confirmation."
    return True, ""


def _validate_safe_git_command(
    tokens: Sequence[str],
    *,
    worktree_root: Path,
    allowed_read_roots: Sequence[Path],
    base_cwd: Path,
) -> tuple[bool, str]:
    """Allow strictly read-only git inspection without config/ext-diff/textconv execution or out-of-scope `-C`."""
    for tok in tokens[1:]:
        if tok in _FORBIDDEN_GIT_FLAGS or tok.startswith(_FORBIDDEN_GIT_PREFIXES):
            return False, f"Git config/exec flag '{tok}' requires confirmation."
        if tok.startswith("-c") and len(tok) > 2 and not tok.startswith("--"):
            return False, f"Git config flag '{tok}' requires confirmation."
    idx = 1
    while idx < len(tokens):
        tok = tokens[idx]
        if tok == "-C":
            if idx + 1 >= len(tokens):
                return False, "Incomplete git -C option."
            target = tokens[idx + 1]
            if _is_sensitive_path(target, base_cwd=base_cwd):
                return False, f"Git targets sensitive path: {Path(target).name}"
            if not any(_path_is_within(target, r, base_cwd=base_cwd) for r in (worktree_root, *allowed_read_roots)):
                return False, f"Git -C targets path outside allowed workspace: {target}"
            idx += 2
            continue
        if tok.startswith("-C") and len(tok) > 2:
            target = tok[3:] if tok.startswith("-C=") else tok[2:]
            if _is_sensitive_path(target, base_cwd=base_cwd):
                return False, f"Git targets sensitive path: {Path(target).name}"
            if not any(_path_is_within(target, r, base_cwd=base_cwd) for r in (worktree_root, *allowed_read_roots)):
                return False, f"Git -C targets path outside allowed workspace: {target}"
            idx += 1
            continue
        if tok.startswith("-"):
            idx += 1
            continue
        subcmd = tok.lower()
        if subcmd not in _SAFE_READONLY_GIT_SUBCMDS:
            return False, f"Git subcommand '{subcmd}' requires explicit confirmation."
        if subcmd == "branch" and any(t in {"-D", "-d", "-m", "-M", "-f", "--delete", "--move"} for t in tokens[idx + 1 :]):
            return False, "Mutating git branch flags require explicit confirmation."
        return True, ""
    return False, "Empty git invocation denied."


class DenyAllPolicy:
    """Auto-rejects every tool permission request (used for pure oneshot turns)."""

    def evaluate(
        self,
        tool_call: dict[str, Any],
        options: list[dict[str, Any]],
    ) -> PermissionDecision:
        name = str(tool_call.get("name") or tool_call.get("kind") or "tool")
        return PermissionDecision(
            allow=False,
            reason=f"Tool execution '{name}' is disabled for oneshot requests.",
            option_id=_pick_option_id(options, allow=False),
        )


class McpOnlyPolicy:
    """Fail-closed policy allowing ONLY explicitly allowlisted MCP tools with `allow_once`.

    Denies ALL shell commands, file reads/writes/edits, unknown/foreign MCP servers,
    and any spoofed tool calls carrying MCP-like rawInput fields.
    """

    def __init__(
        self,
        *,
        allowed_tools: Collection[str],
        allowed_servers: Collection[str] = ("momo",),
    ) -> None:
        self.allowed_tools = frozenset(str(t).strip() for t in allowed_tools if str(t).strip())
        self.allowed_servers = frozenset(str(s).strip() for s in allowed_servers if str(s).strip())

    def evaluate(
        self,
        tool_call: dict[str, Any],
        options: list[dict[str, Any]],
    ) -> PermissionDecision:
        mcp = _extract_mcp_call(tool_call)
        if mcp is not None:
            server, tool, _ = mcp
            if server in self.allowed_servers and tool in self.allowed_tools:
                return PermissionDecision(
                    allow=True,
                    reason=f"Allowlisted MCP tool '{server}/{tool}' permitted.",
                    option_id=_pick_option_id(options, allow=True),
                )
            return PermissionDecision(
                allow=False,
                reason=f"MCP-only policy rejected non-allowlisted MCP tool '{server}/{tool}'.",
                option_id=_pick_option_id(options, allow=False),
            )
        name = str(tool_call.get("name") or tool_call.get("kind") or "tool")
        return PermissionDecision(
            allow=False,
            reason=f"MCP-only policy denied non-MCP tool '{name}'.",
            option_id=_pick_option_id(options, allow=False),
        )


class ReadOnlyPolicy:
    """Strict read-only policy for Dream memory review and ambient triage.

    Allows read-only file inspection strictly inside `allowed_read_roots` (failing closed when
    no paths can be extracted), strictly read-only `momo-cli` queries, and strictly read-only
    MoMo host MCP tools. Auto-rejects ALL file writes, edits, deletes, and arbitrary shell commands.
    """

    def __init__(
        self,
        *,
        allowed_read_roots: Sequence[Path] = (),
        momo_cli_path: Path | None = None,
    ) -> None:
        self.allowed_read_roots = tuple(Path(r) for r in allowed_read_roots)
        self.momo_cli_path = Path(momo_cli_path) if momo_cli_path else None

    def evaluate(
        self,
        tool_call: dict[str, Any],
        options: list[dict[str, Any]],
    ) -> PermissionDecision:
        name = str(tool_call.get("name") or "").strip().lower()
        kind = str(tool_call.get("kind") or "").strip().lower()
        title = str(tool_call.get("title") or name or "tool").strip()

        mcp = _extract_mcp_call(tool_call)
        if mcp is not None:
            server, tool, _ = mcp
            if server == "momo" and tool in MOMO_MCP_READONLY_TOOLS:
                return PermissionDecision(
                    allow=True,
                    reason=f"Read-only MoMo MCP tool '{tool}' permitted.",
                    option_id=_pick_option_id(options, allow=True),
                )
            return PermissionDecision(
                allow=False,
                reason=f"Read-only policy rejected MCP tool '{server}/{tool}'.",
                option_id=_pick_option_id(options, allow=False),
            )

        if kind in {"edit", "delete", "write"} or name in (_MUTATING_TOOL_NAMES - {"run_command", "bash", "shell", "terminal"}):
            return PermissionDecision(
                allow=False,
                reason=f"Read-only policy rejected mutating tool '{name or kind}'.",
                option_id=_pick_option_id(options, allow=False),
            )

        if kind == "execute" or name in {"run_command", "bash", "shell", "terminal"}:
            cmd = _extract_command_line(tool_call)
            if _is_readonly_momo_cli(cmd, self.momo_cli_path):
                return PermissionDecision(
                    allow=True,
                    reason="Read-only momo-cli query permitted.",
                    option_id=_pick_option_id(options, allow=True),
                )
            return PermissionDecision(
                allow=False,
                reason=f"Read-only policy rejected shell command: {cmd[:120]}",
                option_id=_pick_option_id(options, allow=False),
            )

        if name in _READONLY_TOOL_NAMES or kind in {"read", "search", "list"}:
            paths = _extract_tool_paths(tool_call)
            if not paths:
                return PermissionDecision(
                    allow=False,
                    reason=f"Read-only policy denied tool '{title}' with no verifiable target path.",
                    option_id=_pick_option_id(options, allow=False),
                )
            base_cwd = _extract_tool_cwd(tool_call) or (self.allowed_read_roots[0] if self.allowed_read_roots else None)
            for p in paths:
                if _is_sensitive_path(p, base_cwd=base_cwd):
                    return PermissionDecision(
                        allow=False,
                        reason=f"Read-only policy blocked access to sensitive path: {Path(p).name}",
                        option_id=_pick_option_id(options, allow=False),
                    )
                if self.allowed_read_roots and not any(_path_is_within(p, root, base_cwd=base_cwd) for root in self.allowed_read_roots):
                    return PermissionDecision(
                        allow=False,
                        reason=f"Read-only policy blocked read outside allowed workspace: {p}",
                        option_id=_pick_option_id(options, allow=False),
                    )
            return PermissionDecision(
                allow=True,
                reason=f"Read-only tool '{title}' permitted.",
                option_id=_pick_option_id(options, allow=True),
            )

        return PermissionDecision(
            allow=False,
            reason=f"Read-only policy denied unclassified tool '{name or kind}'.",
            option_id=_pick_option_id(options, allow=False),
        )


class ScopedWorktreePolicy:
    """Permission policy confining Worker & Chat writes strictly to an isolated worktree root.

    - Permits read-only inspection strictly within `(worktree_root, *allowed_read_roots)` (excluding secrets).
    - Permits file edits/writes ONLY inside `worktree_root` (verified via realpath & tool Cwd).
    - Permits `momo-cli` & MoMo host MCP tools (read + optional local MoMo state ops) and strictly
      non-interpreter local worktree utilities (no python/node/awk/sed inline code execution).
    - Rejects out-of-worktree writes and external/destructive side-effects, recording structured
      `EscalationRecord` entries and honoring one-time user confirmations via `OneTimeGrantStore`.
    """

    def __init__(
        self,
        worktree_root: Path,
        *,
        momo_cli_path: Path | None = None,
        allowed_read_roots: Sequence[Path] = (),
        allow_momo_cli_writes: bool = True,
        grant_store: OneTimeGrantStore | None = None,
        scope_id: str = "",
    ) -> None:
        self.worktree_root = Path(worktree_root)
        self.momo_cli_path = Path(momo_cli_path) if momo_cli_path else None
        self.allowed_read_roots = tuple(Path(r) for r in allowed_read_roots)
        self.allow_momo_cli_writes = allow_momo_cli_writes
        self.grant_store = grant_store
        self.scope_id = str(scope_id or "").strip()

    def _try_consume_grant(self, target: str, options: list[dict[str, Any]]) -> PermissionDecision | None:
        if not self.grant_store or not self.scope_id or not target:
            return None
        if self.grant_store.consume(self.scope_id, target):
            return PermissionDecision(
                allow=True,
                reason="Permitted by single-use user confirmation grant.",
                option_id=_pick_option_id(options, allow=True),
            )
        return None

    def _deny_with_escalation(
        self,
        *,
        tool_call: dict[str, Any],
        options: list[dict[str, Any]],
        reason: str,
        command_or_path: str = "",
        record_grant_pending: bool = True,
    ) -> PermissionDecision:
        name = str(tool_call.get("name") or "").strip() or "tool"
        kind = str(tool_call.get("kind") or "").strip() or "unknown"
        title = str(tool_call.get("title") or name).strip()[:120]
        target = command_or_path[:1024]
        if record_grant_pending and self.grant_store and self.scope_id and (target or title):
            self.grant_store.record_pending(self.scope_id, target or title)
        esc = EscalationRecord(
            tool_name=name,
            kind=kind,
            title=title,
            reason=reason,
            command_or_path=target,
        )
        return PermissionDecision(
            allow=False,
            reason=reason,
            option_id=_pick_option_id(options, allow=False),
            escalation=esc,
        )

    def evaluate(
        self,
        tool_call: dict[str, Any],
        options: list[dict[str, Any]],
    ) -> PermissionDecision:
        name = str(tool_call.get("name") or "").strip().lower()
        kind = str(tool_call.get("kind") or "").strip().lower()
        tool_cwd = _extract_tool_cwd(tool_call)
        base_cwd = tool_cwd or self.worktree_root

        # 0. MCP tool calls: allow MoMo host MCP tools cleanly; escalate unknown MCP servers.
        mcp = _extract_mcp_call(tool_call)
        if mcp is not None:
            server, tool, _ = mcp
            if server == "momo":
                if tool in (MOMO_MCP_READONLY_TOOLS | MOMO_MCP_NETWORK_READ_TOOLS):
                    return PermissionDecision(
                        allow=True,
                        reason=f"MoMo host MCP tool '{tool}' permitted.",
                        option_id=_pick_option_id(options, allow=True),
                    )
                if self.allow_momo_cli_writes and tool in MOMO_MCP_WRITE_TOOLS:
                    return PermissionDecision(
                        allow=True,
                        reason=f"MoMo host MCP write tool '{tool}' permitted.",
                        option_id=_pick_option_id(options, allow=True),
                    )
            mcp_target = f"mcp:{server}/{tool}"
            if granted := self._try_consume_grant(mcp_target, options):
                return granted
            return self._deny_with_escalation(
                tool_call=tool_call,
                options=options,
                reason=f"MCP tool '{server}/{tool}' is outside MoMo allowlist and requires confirmation.",
                command_or_path=mcp_target,
            )

        # 1. File edits / writes / deletes: MUST target paths strictly inside worktree_root.
        if kind in {"edit", "write", "delete"} or name in (_MUTATING_TOOL_NAMES - {"run_command", "bash", "shell", "terminal"}):
            paths = _extract_tool_paths(tool_call)
            if not paths:
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason="Mutation tool omitted target path; denied outside verified worktree.",
                    record_grant_pending=False,
                )
            for p in paths:
                if _is_write_protected_path(p, base_cwd=base_cwd):
                    return self._deny_with_escalation(
                        tool_call=tool_call,
                        options=options,
                        reason=f"Blocked write to protected/sensitive file: {Path(p).name}",
                        command_or_path=p,
                        record_grant_pending=False,
                    )
            for p in paths:
                if not _path_is_within(p, self.worktree_root, base_cwd=base_cwd):
                    if granted := self._try_consume_grant(p, options):
                        continue
                    return self._deny_with_escalation(
                        tool_call=tool_call,
                        options=options,
                        reason=f"Blocked write outside isolated worktree: {p}",
                        command_or_path=p,
                    )
            return PermissionDecision(
                allow=True,
                reason="File mutation within isolated worktree permitted.",
                option_id=_pick_option_id(options, allow=True),
            )

        # 2. Shell execution: allow safe momo-cli & bounded local worktree commands; block external/destructive.
        if kind == "execute" or name in {"run_command", "bash", "shell", "terminal"}:
            cmd = _extract_command_line(tool_call)
            if not cmd:
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason="Empty shell command denied.",
                    record_grant_pending=False,
                )
            if tool_cwd is not None and _is_sensitive_path(str(tool_cwd)):
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason=f"Blocked command running in sensitive directory: {tool_cwd.name}",
                    command_or_path=cmd,
                    record_grant_pending=False,
                )
            if _EXTERNAL_OR_DESTRUCTIVE_RE.search(cmd) or _CURL_MUTATING_RE.search(cmd):
                if granted := self._try_consume_grant(cmd, options):
                    return granted
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason="External or irreversible command requires explicit user confirmation.",
                    command_or_path=cmd,
                )
            if re.search(r"\brm\s+-[a-zA-Z]*r[a-zA-Z]*f|\brm\s+-[a-zA-Z]*f[a-zA-Z]*r", cmd):
                if granted := self._try_consume_grant(cmd, options):
                    return granted
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason="Destructive recursive delete requires explicit user confirmation.",
                    command_or_path=cmd,
                )

            if _is_readonly_momo_cli(cmd, self.momo_cli_path):
                return PermissionDecision(
                    allow=True,
                    reason="Read-only momo-cli query permitted.",
                    option_id=_pick_option_id(options, allow=True),
                )
            if self.allow_momo_cli_writes:
                permitted_write, subcmd = _is_permitted_momo_cli_write(cmd, self.momo_cli_path)
                if permitted_write:
                    return PermissionDecision(
                        allow=True,
                        reason=f"Local momo-cli '{subcmd}' permitted.",
                        option_id=_pick_option_id(options, allow=True),
                    )

            ok, tokens, _ = _tokenize_single_shell_command(cmd, reject_unquoted_glob=True)
            if not ok or not tokens:
                if granted := self._try_consume_grant(cmd, options):
                    return granted
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason="Chained, redirected, glob-expanded, or unparseable shell command requires user confirmation.",
                    command_or_path=cmd,
                )

            base_cmd = Path(tokens[0]).name.lower()
            if base_cmd not in _SAFE_WORKTREE_CMDS:
                if granted := self._try_consume_grant(cmd, options):
                    return granted
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason=f"Command '{base_cmd}' is outside worktree allowlist and needs confirmation.",
                    command_or_path=cmd,
                )

            if base_cmd == "rg":
                rg_ok, rg_reason = _validate_safe_rg_command(tokens)
                if not rg_ok:
                    if granted := self._try_consume_grant(cmd, options):
                        return granted
                    return self._deny_with_escalation(
                        tool_call=tool_call,
                        options=options,
                        reason=rg_reason,
                        command_or_path=cmd,
                    )

            if base_cmd == "git":
                git_ok, git_reason = _validate_safe_git_command(
                    tokens,
                    worktree_root=self.worktree_root,
                    allowed_read_roots=self.allowed_read_roots,
                    base_cwd=base_cwd,
                )
                if not git_ok:
                    if granted := self._try_consume_grant(cmd, options):
                        return granted
                    return self._deny_with_escalation(
                        tool_call=tool_call,
                        options=options,
                        reason=git_reason,
                        command_or_path=cmd,
                    )

            # Verify effective command Cwd is inside allowed roots.
            allowed_bases = (
                (self.worktree_root, *self.allowed_read_roots)
                if base_cmd in (_SAFE_LOCAL_READ_CMDS | {"git"})
                else (self.worktree_root,)
            )
            if tool_cwd is not None and not any(_path_is_within(str(tool_cwd), r) for r in allowed_bases):
                if granted := self._try_consume_grant(cmd, options):
                    return granted
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason=f"Command working directory is outside allowed workspace: {tool_cwd}",
                    command_or_path=cmd,
                )

            # Inspect EVERY positional arg, `--opt=/path`, and attached `-o/path` value against base_cwd & secrets.
            is_mutating_cmd = base_cmd in _SAFE_WORKTREE_MUTATING_CMDS
            for arg in _extract_candidate_arg_paths(tokens[1:]):
                if (is_mutating_cmd and _is_write_protected_path(arg, base_cwd=base_cwd)) or _is_sensitive_path(arg, base_cwd=base_cwd):
                    return self._deny_with_escalation(
                        tool_call=tool_call,
                        options=options,
                        reason=f"Command references protected/sensitive path: {Path(arg).name}",
                        command_or_path=cmd,
                        record_grant_pending=False,
                    )
                if arg.startswith(("/", "~")) or ".." in Path(arg).parts or "/" in arg:
                    if not any(_path_is_within(arg, root, base_cwd=base_cwd) for root in allowed_bases):
                        if granted := self._try_consume_grant(cmd, options):
                            return granted
                        return self._deny_with_escalation(
                            tool_call=tool_call,
                            options=options,
                            reason=f"Command targets path outside isolated worktree: {arg}",
                            command_or_path=cmd,
                        )
            return PermissionDecision(
                allow=True,
                reason=f"Scoped worktree command '{base_cmd}' permitted.",
                option_id=_pick_option_id(options, allow=True),
            )

        # 3. Read-only tools: MUST extract verifiable paths inside allowed roots (and never secrets).
        if name in _READONLY_TOOL_NAMES or kind in {"read", "search", "list"}:
            paths = _extract_tool_paths(tool_call)
            if not paths:
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason=f"Read tool '{name or kind}' omitted target path; denied for safety.",
                    record_grant_pending=False,
                )
            read_roots = (self.worktree_root, *self.allowed_read_roots)
            for p in paths:
                if _is_sensitive_path(p, base_cwd=base_cwd):
                    return self._deny_with_escalation(
                        tool_call=tool_call,
                        options=options,
                        reason=f"Blocked reading sensitive path: {Path(p).name}",
                        command_or_path=p,
                        record_grant_pending=False,
                    )
                if not any(_path_is_within(p, root, base_cwd=base_cwd) for root in read_roots):
                    if granted := self._try_consume_grant(p, options):
                        continue
                    return self._deny_with_escalation(
                        tool_call=tool_call,
                        options=options,
                        reason=f"Blocked read outside allowed workspace: {p}",
                        command_or_path=p,
                    )
            return PermissionDecision(
                allow=True,
                reason="Read-only tool permitted.",
                option_id=_pick_option_id(options, allow=True),
            )

        return self._deny_with_escalation(
            tool_call=tool_call,
            options=options,
            reason=f"Unclassified tool '{name or kind}' requires explicit confirmation.",
            record_grant_pending=False,
        )


def format_escalations_as_momo_choices(escalations: Sequence[EscalationRecord]) -> str:
    """Render policy-blocked out-of-scope or external actions as a native `momo-choices` card."""
    if not escalations:
        return ""
    options: list[dict[str, str]] = []
    seen_labels: set[str] = set()
    for esc in escalations[:3]:
        target = esc.command_or_path or esc.title
        # Show the full command/path so the user sees 100% of what they are approving.
        label = f"允许执行：{target}"
        if label in seen_labels:
            continue
        seen_labels.add(label)
        options.append({
            "label": label,
            "detail": esc.reason[:80],
            "reply": f"{_CONFIRM_PREFIX}{target}",
        })
    if not options:
        return ""
    card = {
        "title": "以下操作涉及工作区外改动或外部影响，是否确认继续？",
        "multi": False,
        "options": options,
        "submit_label": "确认执行",
        "dismiss_label": "先不用",
    }
    return "```momo-choices\n" + json.dumps(card, ensure_ascii=False) + "\n```"


def _split_model_and_effort(model_id: str) -> tuple[str, str | None]:
    for suffix in ("-xhigh", "-high", "-medium", "-low"):
        if model_id.endswith(suffix):
            return model_id[: -len(suffix)], suffix[1:]
    return model_id, None


class AgyAcpClient:
    """Resilient ACP v1 stdio JSON-RPC 2.0 client managing one `agy acp` subprocess."""

    def __init__(
        self,
        *,
        binary: str | None = None,
        cwd: Path | None = None,
        env: dict[str, str] | None = None,
        extra_args: Sequence[str] = (),
        cmd_override: Sequence[str] | None = None,
        cli_dir_name: str | None = DEFAULT_AGY_CLI_DIR_NAME,
        add_dirs: Sequence[Path] = (),
        on_stderr_line: Callable[[str], None] | None = None,
    ) -> None:
        self._binary = binary
        self._cwd = Path(cwd) if cwd is not None else Path.cwd()
        self._env = dict(env) if env is not None else None
        self._extra_args = tuple(extra_args)
        self._cmd_override = tuple(cmd_override) if cmd_override is not None else None
        self._cli_dir_name = cli_dir_name
        self._add_dirs = tuple(Path(d) for d in add_dirs)
        self._on_stderr_line = on_stderr_line
        self._proc: subprocess.Popen[str] | None = None
        self._req_counter = itertools.count(1)
        self._lifecycle_lock = threading.RLock()
        self._write_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._pending: dict[Any, tuple[threading.Event, dict[str, Any], subprocess.Popen[str] | None]] = {}
        self._session_policies: dict[str, PermissionPolicy] = {}
        self._session_escalations: dict[str, list[EscalationRecord]] = {}
        self._session_update_hooks: dict[str, Callable[[dict[str, Any]], None]] = {}
        self._stderr_tail: deque[str] = deque(maxlen=100)
        self._initialized = False
        self._agent_info: dict[str, Any] = {}
        self._agent_capabilities: dict[str, Any] = {}
        self._auth_methods: list[dict[str, Any]] = []
        self._closed = False

    @property
    def alive(self) -> bool:
        proc = self._proc
        return proc is not None and proc.poll() is None and not self._closed

    @property
    def agent_info(self) -> dict[str, Any]:
        return dict(self._agent_info)

    @property
    def agent_capabilities(self) -> dict[str, Any]:
        return dict(self._agent_capabilities)

    @property
    def auth_methods(self) -> list[dict[str, Any]]:
        return list(self._auth_methods)

    @property
    def stderr_tail(self) -> list[str]:
        return list(self._stderr_tail)

    def _build_command(self) -> list[str]:
        if self._cmd_override is not None:
            return list(self._cmd_override)
        from .auth import find_agy_binary

        cli = self._binary or find_agy_binary()
        if not cli:
            raise AcpError("Antigravity CLI (agy) binary not found")
        # Always enforce --sandbox, --disable-telemetry, --include-default-customizations=false,
        # and a MoMo-owned --cli_dir_name locking toolPermission="request-review".
        cmd = [
            cli,
            "acp",
            "--stdio",
            "--disable-telemetry",
            "--sandbox",
            "--include-default-customizations=false",
        ]
        if self._cli_dir_name:
            ensure_isolated_agy_cli_dir(self._cli_dir_name)
            cmd.extend(["--cli_dir_name", self._cli_dir_name])
        for extra_dir in self._add_dirs:
            resolved = Path(extra_dir).expanduser().resolve()
            if resolved.exists():
                cmd.extend(["--add-dir", str(resolved)])
        cmd.extend(self._extra_args)
        return cmd

    def start(self, *, init_timeout: float = 30.0) -> dict[str, Any]:
        """Spawn the ACP process (if not running) and complete the v1 `initialize` handshake."""
        with self._lifecycle_lock:
            if self.alive and self._initialized:
                return self._agent_capabilities
            self.close()
            self._closed = False
            self._cwd.mkdir(parents=True, exist_ok=True)
            cmd = self._build_command()
            proc = subprocess.Popen(
                cmd,
                cwd=str(self._cwd),
                env=self._env,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                bufsize=1,
                start_new_session=True,
            )
            self._proc = proc
            threading.Thread(target=self._read_stdout_loop, args=(proc,), name="agy-acp-stdout", daemon=True).start()
            threading.Thread(target=self._read_stderr_loop, args=(proc,), name="agy-acp-stderr", daemon=True).start()
            try:
                result = self._rpc(
                    "initialize",
                    {
                        "protocolVersion": 1,
                        "clientCapabilities": {},
                        "clientInfo": {"name": "MoMoAgent", "version": "1.0.0"},
                    },
                    timeout=init_timeout,
                    owner_proc=proc,
                )
            except Exception:
                self.close()
                raise
            self._agent_info = dict(result.get("agentInfo") or {})
            self._agent_capabilities = dict(result.get("agentCapabilities") or {})
            raw_methods = result.get("authMethods")
            self._auth_methods = list(raw_methods) if isinstance(raw_methods, list) else []
            self._initialized = True
            return result

    def _send_frame(self, payload: dict[str, Any], *, write_timeout: float = 5.0) -> None:
        proc = self._proc
        if proc is None or proc.stdin is None or proc.poll() is not None:
            raise AcpProcessExitedError("ACP process is not running")
        encoded = json.dumps(payload, ensure_ascii=False) + "\n"
        if not self._write_lock.acquire(timeout=write_timeout):
            raise AcpTimeoutError("ACP stdin write lock timed out")
        try:
            try:
                proc.stdin.write(encoded)
                proc.stdin.flush()
            except (BrokenPipeError, OSError) as exc:
                raise AcpProcessExitedError(f"Failed writing to ACP stdin: {exc}") from exc
        finally:
            self._write_lock.release()

    def _read_stderr_loop(self, proc: subprocess.Popen[str]) -> None:
        if proc.stderr is None:
            return
        with contextlib.suppress(Exception):
            for line in proc.stderr:
                text = line.rstrip()
                if text:
                    self._stderr_tail.append(text[:500])
                    if self._on_stderr_line is not None:
                        with contextlib.suppress(Exception):
                            self._on_stderr_line(text)

    def _read_stdout_loop(self, proc: subprocess.Popen[str]) -> None:
        if proc.stdout is None:
            return
        try:
            for raw_line in proc.stdout:
                line = raw_line.strip()
                if not line:
                    continue
                try:
                    msg = json.loads(line)
                except json.JSONDecodeError:
                    # Tolerate stray non-JSON stdout frames without crashing the transport.
                    continue
                if not isinstance(msg, dict):
                    continue
                if self._proc is not proc:
                    break
                self._dispatch_incoming(msg)
        finally:
            # Scope pending failures strictly to `proc` so an exiting old process never fails a fresh start().
            self._fail_pending_for_proc(
                proc,
                AcpProcessExitedError(
                    f"ACP process exited (code={proc.poll()}): {'; '.join(list(self._stderr_tail)[-3:])}"
                ),
            )

    def _fail_pending_for_proc(self, proc: subprocess.Popen[str] | None, exc: Exception) -> None:
        to_fail: list[tuple[threading.Event, dict[str, Any]]] = []
        with self._state_lock:
            for rid in list(self._pending):
                ev, box, owner = self._pending[rid]
                if proc is None or owner is proc:
                    self._pending.pop(rid, None)
                    to_fail.append((ev, box))
        for ev, box in to_fail:
            box["exception"] = exc
            ev.set()

    def _dispatch_incoming(self, msg: dict[str, Any]) -> None:
        has_id = "id" in msg and msg["id"] is not None
        has_method = isinstance(msg.get("method"), str) and bool(msg["method"])

        # 1. Server -> client RPC request (e.g. session/request_permission)
        if has_method and has_id:
            self._handle_server_request(msg)
            return

        # 2. Server -> client response to our outgoing RPC
        if has_id and ("result" in msg or "error" in msg):
            rid = msg["id"]
            with self._state_lock:
                entry = self._pending.pop(rid, None)
            if entry is not None:
                ev, box, _ = entry
                box["response"] = msg
                ev.set()
            return

        # 3. Server -> client notification (e.g. session/update)
        if has_method:
            params = msg.get("params") if isinstance(msg.get("params"), dict) else {}
            sid = str(params.get("sessionId") or "")
            with self._state_lock:
                hook = self._session_update_hooks.get(sid)
            if hook is not None:
                with contextlib.suppress(Exception):
                    hook(msg)

    def _handle_server_request(self, msg: dict[str, Any]) -> None:
        req_id = msg["id"]
        method = str(msg.get("method") or "")
        params = msg.get("params") if isinstance(msg.get("params"), dict) else {}

        if method == "session/request_permission":
            sid = str(params.get("sessionId") or "")
            tool_call = params.get("toolCall") if isinstance(params.get("toolCall"), dict) else {}
            options = params.get("options") if isinstance(params.get("options"), list) else []
            with self._state_lock:
                policy = self._session_policies.get(sid) or DenyAllPolicy()
                esc_list = self._session_escalations.get(sid)
            try:
                decision = policy.evaluate(tool_call, options)
            except Exception as exc:
                decision = PermissionDecision(
                    allow=False,
                    reason=f"Permission policy evaluation failed safely: {exc}",
                    option_id=_pick_option_id(options, allow=False),
                )
            if decision.escalation is not None and esc_list is not None:
                esc_list.append(decision.escalation)
            rpc_result = _decision_to_rpc_result(decision, options)
            with contextlib.suppress(AcpError):
                self._send_frame({"jsonrpc": "2.0", "id": req_id, "result": rpc_result})
            return

        # Unknown server->client RPC method: fail cleanly with JSON-RPC method-not-found.
        with contextlib.suppress(AcpError):
            self._send_frame({
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32601, "message": f"Unsupported client method: {method}"},
            })

    def _rpc(
        self,
        method: str,
        params: dict[str, Any],
        *,
        timeout: float = 45.0,
        stop: threading.Event | None = None,
        cancel_session_id: str | None = None,
        owner_proc: subprocess.Popen[str] | None = None,
    ) -> dict[str, Any]:
        proc = owner_proc or self._proc
        rid = next(self._req_counter)
        ev = threading.Event()
        box: dict[str, Any] = {}
        with self._state_lock:
            self._pending[rid] = (ev, box, proc)
        try:
            self._send_frame({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
        except Exception:
            with self._state_lock:
                self._pending.pop(rid, None)
            raise

        deadline = time.monotonic() + float(timeout)
        cancel_sent = False
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                with self._state_lock:
                    self._pending.pop(rid, None)
                if cancel_session_id and not cancel_sent:
                    with contextlib.suppress(Exception):
                        self.cancel(cancel_session_id)
                raise AcpTimeoutError(f"ACP {method} timed out after {timeout:.1f}s")
            if stop is not None and stop.is_set() and not cancel_sent:
                cancel_sent = True
                if cancel_session_id:
                    with contextlib.suppress(Exception):
                        self.cancel(cancel_session_id)
                    # Give server a short window to acknowledge cancellation before unblocking.
                    deadline = min(deadline, time.monotonic() + 5.0)
                else:
                    with self._state_lock:
                        self._pending.pop(rid, None)
                    raise AcpTimeoutError(f"ACP {method} cancelled")
            wait_step = min(remaining, 0.2 if stop is not None else remaining)
            if ev.wait(timeout=wait_step):
                break

        if "exception" in box:
            raise box["exception"]
        resp = box.get("response") or {}
        if "error" in resp:
            err = resp["error"] if isinstance(resp["error"], dict) else {"code": -1, "message": str(resp["error"])}
            raise AcpRpcError(
                int(err.get("code", -1)),
                str(err.get("message") or "unknown error"),
                data=err.get("data"),
            )
        result = resp.get("result")
        return result if isinstance(result, dict) else {"value": result}

    def authenticate(
        self,
        method_id: str = "oauth-personal",
        *,
        timeout: float = 290.0,
        stop: threading.Event | None = None,
    ) -> dict[str, Any]:
        """Run official ACP JSON-RPC `authenticate` (starts loopback OAuth callback & browser flow)."""
        if not self.alive or not self._initialized:
            self.start()
        return self._rpc("authenticate", {"methodId": method_id}, timeout=timeout, stop=stop)

    def new_session(
        self,
        *,
        cwd: Path | None = None,
        system_prompt_append: str = "",
        model: str = "",
        mode: str = "",
        mcp_servers: Sequence[dict[str, Any]] = (),
        timeout: float = 30.0,
    ) -> str:
        """Create a new ACP session with optional `_meta.antigravity.systemPrompt.append`, MCP servers, and model."""
        if not self.alive or not self._initialized:
            self.start()
        params: dict[str, Any] = {
            "cwd": str((cwd or self._cwd).resolve()),
            "mcpServers": list(mcp_servers),
        }
        if system_prompt_append.strip():
            params["_meta"] = {
                "antigravity": {
                    "systemPrompt": {
                        "append": system_prompt_append,
                    }
                }
            }
        deadline = time.monotonic() + float(timeout)
        result = self._rpc("session/new", params, timeout=timeout)
        sid = str(result.get("sessionId") or "").strip()
        if not sid:
            raise AcpError("ACP session/new returned empty sessionId")
        if model.strip():
            rem = max(1.0, deadline - time.monotonic())
            self.set_model(sid, model.strip(), timeout=min(15.0, rem))
        if mode.strip():
            rem = max(1.0, deadline - time.monotonic())
            with contextlib.suppress(AcpRpcError):
                self.set_config_option(sid, "mode", mode.strip(), timeout=min(15.0, rem))
        return sid

    def resume_session(
        self,
        session_id: str,
        *,
        cwd: Path | None = None,
        mcp_servers: Sequence[dict[str, Any]] = (),
        timeout: float = 30.0,
    ) -> dict[str, Any]:
        """Resume an existing ACP session, falling back to `session/load` if needed."""
        if not self.alive or not self._initialized:
            self.start()
        params = {
            "sessionId": session_id,
            "cwd": str((cwd or self._cwd).resolve()),
            "mcpServers": list(mcp_servers),
        }
        try:
            return self._rpc("session/resume", params, timeout=timeout)
        except AcpRpcError as exc:
            if exc.code == -32601:
                return self._rpc("session/load", params, timeout=timeout)
            raise

    def set_model(self, session_id: str, model_id: str, *, timeout: float = 15.0) -> None:
        """Switch session model via `session/set_model`, falling back to `set_config_option`."""
        deadline = time.monotonic() + float(timeout)
        try:
            self._rpc("session/set_model", {"sessionId": session_id, "modelId": model_id}, timeout=timeout)
            return
        except AcpRpcError:
            base, effort = _split_model_and_effort(model_id)
            rem = max(1.0, deadline - time.monotonic())
            self.set_config_option(session_id, "model", base, timeout=rem)
            if effort:
                rem2 = max(1.0, deadline - time.monotonic())
                with contextlib.suppress(AcpRpcError):
                    self.set_config_option(session_id, "thought_level", effort, timeout=rem2)

    def set_config_option(self, session_id: str, config_id: str, value: str, *, timeout: float = 15.0) -> dict[str, Any]:
        return self._rpc(
            "session/set_config_option",
            {"sessionId": session_id, "configId": config_id, "value": value},
            timeout=timeout,
        )

    def prompt(
        self,
        session_id: str,
        content: str | Sequence[dict[str, Any]],
        *,
        policy: PermissionPolicy | None = None,
        timeout: float = 180.0,
        stop: threading.Event | None = None,
        on_update: Callable[[dict[str, Any]], None] | None = None,
    ) -> AcpTurnResult:
        """Execute one `session/prompt` turn while enforcing `policy` on all permission requests."""
        if isinstance(content, str):
            blocks: list[dict[str, Any]] = [{"type": "text", "text": content}]
        else:
            blocks = list(content)

        chunks: list[str] = []
        tool_calls: list[dict[str, Any]] = []
        updates: list[dict[str, Any]] = []
        escalations: list[EscalationRecord] = []

        def _handle_update(msg: dict[str, Any]) -> None:
            updates.append(msg)
            params = msg.get("params") if isinstance(msg.get("params"), dict) else {}
            su = params.get("update") if isinstance(params.get("update"), dict) else {}
            utype = str(su.get("sessionUpdate") or "")
            if utype == "agent_message_chunk":
                body = su.get("content") if isinstance(su.get("content"), dict) else {}
                piece = body.get("text")
                if isinstance(piece, str):
                    chunks.append(piece)
            elif utype in {"tool_call", "tool_call_update"}:
                tool_calls.append(su)
            if on_update is not None:
                on_update(su)

        active_policy = policy or DenyAllPolicy()
        with self._state_lock:
            self._session_policies[session_id] = active_policy
            self._session_escalations[session_id] = escalations
            self._session_update_hooks[session_id] = _handle_update
        try:
            result = self._rpc(
                "session/prompt",
                {"sessionId": session_id, "prompt": blocks},
                timeout=timeout,
                stop=stop,
                cancel_session_id=session_id,
            )
        finally:
            with self._state_lock:
                self._session_update_hooks.pop(session_id, None)
                self._session_escalations.pop(session_id, None)
                self._session_policies.pop(session_id, None)

        raw_usage = result.get("usage") if isinstance(result.get("usage"), dict) else {}
        usage = {str(k): int(v) for k, v in raw_usage.items() if isinstance(v, (int, float))}
        return AcpTurnResult(
            text="".join(chunks).strip(),
            stop_reason=str(result.get("stopReason") or "end_turn"),
            usage=usage,
            tool_calls=tool_calls,
            escalations=list(escalations),
            updates=updates,
        )

    def cancel(self, session_id: str) -> None:
        """Send an asynchronous `session/cancel` JSON-RPC notification."""
        self._send_frame({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": session_id}})

    def close_session(self, session_id: str, *, timeout: float = 5.0) -> None:
        """Close an ACP session cleanly (best-effort)."""
        if not self.alive:
            return
        with contextlib.suppress(AcpError):
            self._rpc("session/close", {"sessionId": session_id}, timeout=timeout)

    def close(self) -> None:
        """Terminate and reap the ACP subprocess group so zero zombie processes remain."""
        with self._lifecycle_lock:
            self._closed = True
            self._initialized = False
            proc = self._proc
            self._proc = None
        if proc is None:
            return
        with contextlib.suppress(Exception):
            if proc.stdin and not proc.stdin.closed:
                proc.stdin.close()
        if proc.poll() is None:
            with contextlib.suppress(ProcessLookupError, OSError):
                os.killpg(proc.pid, signal.SIGTERM)
            try:
                proc.wait(timeout=2.0)
            except subprocess.TimeoutExpired:
                with contextlib.suppress(ProcessLookupError, OSError):
                    os.killpg(proc.pid, signal.SIGKILL)
                with contextlib.suppress(Exception):
                    proc.wait(timeout=2.0)
        for stream in (proc.stdout, proc.stderr):
            if stream is not None:
                with contextlib.suppress(Exception):
                    stream.close()
        self._fail_pending_for_proc(proc, AcpProcessExitedError("ACP client closed"))

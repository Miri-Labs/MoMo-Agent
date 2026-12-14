"""Deterministic client-side permission policies, shell lexer, and single-use grants for AGY ACP.

Split cleanly from `acp_client.py` so every security gate (`DenyAllPolicy`, `McpOnlyPolicy`,
`ImageGeneratorOnlyPolicy`, `ReadOnlyPolicy`, `ScopedWorktreePolicy`, `InteractiveChatPolicy`),
command validator, policy factory (`build_chat_policy`), and `momo-choices` escalation formatter
can be audited in one self-contained module.
"""
from __future__ import annotations

from collections.abc import Collection, Sequence
import contextlib
from dataclasses import dataclass
import fnmatch
import glob
import hashlib
import html
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import stat
import threading
import time
from typing import Any, Protocol


@dataclass(frozen=True)
class EscalationRecord:
    """Structured record of a grantable permission denial that can be confirmed by the user."""

    tool_name: str
    kind: str
    title: str
    reason: str
    command_or_path: str = ""
    grant_id: str = ""


@dataclass(frozen=True)
class PermissionDecision:
    """Result returned by a client-side PermissionPolicy."""

    allow: bool
    reason: str
    option_id: str | None = None
    escalation: EscalationRecord | None = None


class PermissionPolicy(Protocol):
    """Deterministic client-side gate evaluated on every `session/request_permission`."""

    def evaluate(
        self,
        tool_call: dict[str, Any],
        options: list[dict[str, Any]],
    ) -> PermissionDecision: ...


_CONFIRM_PREFIX = "我确认授权执行这一项："
_GRANT_ID_RE = re.compile(r"^[0-9a-f]{12}$")
_CONFIRM_REPLY_RE = re.compile(r"^\[#([0-9a-f]{12})\]\s+(.+)$")
_HOST_GRANT_TOKEN_RE = re.compile(r"\[#[0-9a-f]{12}\]")
_REDACTED_GRANT_TOKEN = "[#redacted]"


def redact_host_grant_tokens(text: str) -> str:
    """Mask host-minted `[#<12-hex>]` confirmation tokens before returning conversation/evidence text to ACP."""
    if not text or "[#" not in text:
        return text
    return _HOST_GRANT_TOKEN_RE.sub(_REDACTED_GRANT_TOKEN, text)


def redact_host_grant_tokens_in_payload(value: Any) -> Any:
    """Recursively mask host `[#<12-hex>]` tokens across strings, lists, tuples, and dicts."""
    if isinstance(value, str):
        return redact_host_grant_tokens(value)
    if isinstance(value, list):
        return [redact_host_grant_tokens_in_payload(item) for item in value]
    if isinstance(value, tuple):
        return tuple(redact_host_grant_tokens_in_payload(item) for item in value)
    if isinstance(value, dict):
        return {k: redact_host_grant_tokens_in_payload(v) for k, v in value.items()}
    return value


def _normalize_grant_target(target: str) -> str:
    return " ".join(str(target or "").strip().split())


class OneTimeGrantStore:
    """Scoped, expiring, single-use confirmation grant store backing `momo-choices` escalations.

    Each pending escalation is bound to an unpredictable host-side `grant_id` (`secrets.token_hex(6)`)
    that is NEVER exposed to the ACP model, `PermissionDecision.reason`, or tool output. Only user
    confirmations echoing the exact `[#<grant_id>] <target>` minted by the host can promote a pending
    escalation into a single-use grant, closing prompt-injected or spoofed `momo-choices` bypasses.
    """

    def __init__(self, *, default_ttl: float = 600.0) -> None:
        self._lock = threading.Lock()
        self._default_ttl = float(default_ttl)
        # (scope_id, grant_id, normalized_target) -> expires_at monotonic
        self._pending: dict[tuple[str, str, str], float] = {}
        # (scope_id, normalized_target) -> expires_at monotonic
        self._grants: dict[tuple[str, str], float] = {}

    def _prune_locked(self, now: float) -> None:
        for store in (self._pending, self._grants):
            expired = [k for k, exp in store.items() if exp <= now]
            for k in expired:
                store.pop(k, None)

    def record_pending(self, scope_id: str, target: str, *, ttl: float | None = None) -> str:
        norm = _normalize_grant_target(target)
        if not scope_id or not norm:
            return ""
        now = time.monotonic()
        exp = now + float(ttl if ttl is not None else self._default_ttl)
        grant_id = secrets.token_hex(6)
        with self._lock:
            self._prune_locked(now)
            while (scope_id, grant_id, norm) in self._pending:
                grant_id = secrets.token_hex(6)
            self._pending[(scope_id, grant_id, norm)] = exp
        return grant_id

    def grant_once(self, scope_id: str, target: str, *, ttl: float | None = None) -> None:
        norm = _normalize_grant_target(target)
        if not scope_id or not norm:
            return
        now = time.monotonic()
        with self._lock:
            self._prune_locked(now)
            self._grants[(scope_id, norm)] = now + float(ttl if ttl is not None else self._default_ttl)

    def approve_from_user_reply(self, scope_id: str, user_text: str, *, ttl: float | None = None) -> list[str]:
        """Promote user-confirmed pending escalations into single-use grants for `scope_id`.

        Requires an exact `[#<grant_id>] <target>` immediately after `_CONFIRM_PREFIX` matching
        a live entry in `self._pending` for `(scope_id, grant_id, norm_target)`.
        """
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
                rest = stripped[len(_CONFIRM_PREFIX) :].strip()
                match = _CONFIRM_REPLY_RE.match(rest)
                if not match:
                    continue
                grant_id = match.group(1)
                target = _normalize_grant_target(match.group(2))
                if not target:
                    continue
                pending_key = (scope_id, grant_id, target)
                if pending_key in self._pending:
                    self._pending.pop(pending_key, None)
                    # Clear any duplicate pending tokens for the same (scope_id, target) to prevent replay.
                    for stale_key in [k for k in self._pending if k[0] == scope_id and k[2] == target]:
                        self._pending.pop(stale_key, None)
                    self._grants[(scope_id, target)] = now + float(ttl if ttl is not None else self._default_ttl)
                    approved.append(target)
        return approved

    def has_grant(self, scope_id: str, target: str) -> bool:
        """Return True if a valid unconsumed single-use grant exists for `(scope_id, target)`."""
        norm = _normalize_grant_target(target)
        if not scope_id or not norm:
            return False
        now = time.monotonic()
        with self._lock:
            self._prune_locked(now)
            exp = self._grants.get((scope_id, norm))
            return exp is not None and exp > now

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

    def consume_all(self, scope_id: str, targets: Sequence[str]) -> bool:
        """Atomically verify and consume valid single-use grants for every target, or consume none."""
        norms = list(dict.fromkeys(_normalize_grant_target(t) for t in targets))
        if not scope_id or not norms or any(not n for n in norms):
            return False
        now = time.monotonic()
        with self._lock:
            self._prune_locked(now)
            if not all((scope_id, n) in self._grants and self._grants[(scope_id, n)] > now for n in norms):
                return False
            for n in norms:
                self._grants.pop((scope_id, n), None)
            return True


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
        netloc = unquote(parsed.netloc or "")
        path = unquote(parsed.path or "")
        if netloc and netloc.lower() != "localhost":
            if path and not path.startswith("/"):
                return f"/{netloc}/{path}"
            return f"/{netloc}{path}"
        return path
    return val


_TOOL_PATH_KEYS = (
    "Path",
    "path",
    "TargetFile",
    "target_file",
    "TargetPath",
    "targetPath",
    "file_path",
    "FilePath",
    "filePath",
    "AbsolutePath",
    "AbsoluteUri",
    "DirectoryPath",
    "directoryPath",
    "directory",
    "SearchPath",
    "searchPath",
    "SearchDirectory",
    "search_directory",
    "SourcePath",
    "DestinationPath",
    "ScriptPath",
    "script_path",
    "scriptPath",
    "Uri",
    "uri",
    "FileUri",
    "TargetUri",
    "File",
    "file",
)
_TOOL_PATH_LIST_KEYS = ("Paths", "paths", "Files", "files", "Uris", "uris")


def _extract_paths_from_mapping(mapping: dict[str, Any]) -> list[str]:
    paths: list[str] = []
    for key in _TOOL_PATH_KEYS:
        val = mapping.get(key)
        if isinstance(val, str) and val.strip():
            norm = _normalize_candidate_path(val)
            if norm:
                paths.append(norm)
    for key in _TOOL_PATH_LIST_KEYS:
        vals = mapping.get(key)
        if isinstance(vals, list):
            for item in vals:
                if isinstance(item, str) and item.strip():
                    norm = _normalize_candidate_path(item)
                    if norm:
                        paths.append(norm)
    return paths


def _extract_tool_paths(tool_call: dict[str, Any]) -> list[str]:
    paths: list[str] = []
    args = tool_call.get("args") if isinstance(tool_call.get("args"), dict) else {}
    raw = tool_call.get("rawInput") if isinstance(tool_call.get("rawInput"), dict) else {}
    for mapping in (args, raw):
        paths.extend(_extract_paths_from_mapping(mapping))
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


_EXPLICIT_COMMAND_KEYS = ("CommandLine", "command", "cmd", "command_line")
_INLINE_SCRIPT_KEYS = ("Script", "script")
_WORKFLOW_SCRIPT_PATH_KEYS = ("ScriptPath", "script_path", "scriptPath")
_SHELL_TOOL_NAMES = frozenset({"run_command", "bash", "shell", "terminal"})


def _has_explicit_command_input(tool_call: dict[str, Any]) -> bool:
    args = tool_call.get("args") if isinstance(tool_call.get("args"), dict) else {}
    raw = tool_call.get("rawInput") if isinstance(tool_call.get("rawInput"), dict) else {}
    for mapping in (args, raw):
        for key in _EXPLICIT_COMMAND_KEYS:
            val = mapping.get(key)
            if isinstance(val, str) and val.strip():
                return True
    return False


def _extract_inline_scripts(tool_call: dict[str, Any]) -> list[str]:
    scripts: list[str] = []
    args = tool_call.get("args") if isinstance(tool_call.get("args"), dict) else {}
    raw = tool_call.get("rawInput") if isinstance(tool_call.get("rawInput"), dict) else {}
    for mapping in (args, raw):
        for key in _INLINE_SCRIPT_KEYS:
            val = mapping.get(key)
            if isinstance(val, str) and val.strip():
                scripts.append(val)
    return list(dict.fromkeys(scripts))


def _extract_workflow_script_paths(tool_call: dict[str, Any]) -> list[str]:
    found: list[str] = []
    args = tool_call.get("args") if isinstance(tool_call.get("args"), dict) else {}
    raw = tool_call.get("rawInput") if isinstance(tool_call.get("rawInput"), dict) else {}
    for mapping in (args, raw):
        for key in _WORKFLOW_SCRIPT_PATH_KEYS:
            val = mapping.get(key)
            if isinstance(val, str) and val.strip():
                found.append(val.strip())
    return list(dict.fromkeys(found))


def _is_workflow_tool_call(
    tool_call: dict[str, Any],
    *,
    inline_scripts: Sequence[str] | None = None,
) -> bool:
    name = str(tool_call.get("name") or "").strip().lower()
    if name == "run_workflow":
        return True
    scripts = _extract_inline_scripts(tool_call) if inline_scripts is None else inline_scripts
    if scripts:
        return True
    return bool(_extract_workflow_script_paths(tool_call))


def _is_shell_tool_call(
    tool_call: dict[str, Any],
    *,
    mcp: tuple[str, str, dict[str, Any]] | None,
    is_workflow: bool,
) -> bool:
    if mcp is not None or is_workflow:
        return False
    name = str(tool_call.get("name") or "").strip().lower()
    kind = str(tool_call.get("kind") or "").strip().lower()
    return (
        _has_explicit_command_input(tool_call)
        or name in _SHELL_TOOL_NAMES
        or (not name and kind == "execute")
    )


def _anchor_dir(path: Path) -> Path:
    return Path(os.path.abspath(str(Path(path).expanduser())))


def _extract_tool_cwd(tool_call: dict[str, Any]) -> Path | None:
    args = tool_call.get("args") if isinstance(tool_call.get("args"), dict) else {}
    raw = tool_call.get("rawInput") if isinstance(tool_call.get("rawInput"), dict) else {}
    for mapping in (raw, args):
        for key in ("Cwd", "cwd", "WorkingDirectory", "working_directory", "workdir"):
            val = mapping.get(key)
            if isinstance(val, str) and val.strip():
                return Path(_normalize_candidate_path(val)).expanduser()
    return None


def _resolve_tool_cwd(
    tool_call: dict[str, Any],
    anchor_root: Path | None,
) -> tuple[Path | None, Path | None]:
    """Resolve `tool_cwd` anchored to `anchor_root` so relative `Cwd` never drifts to daemon cwd."""
    raw_cwd = _extract_tool_cwd(tool_call)
    anchored_root = _anchor_dir(anchor_root) if anchor_root is not None else None
    if raw_cwd is None:
        return None, anchored_root
    if raw_cwd.is_absolute():
        resolved = Path(os.path.abspath(str(raw_cwd)))
    elif anchored_root is not None:
        resolved = Path(os.path.abspath(str(anchored_root / raw_cwd)))
    else:
        resolved = _anchor_dir(raw_cwd)
    return resolved, resolved


def _extract_command_line(tool_call: dict[str, Any]) -> str:
    args = tool_call.get("args") if isinstance(tool_call.get("args"), dict) else {}
    raw = tool_call.get("rawInput") if isinstance(tool_call.get("rawInput"), dict) else {}
    for mapping in (args, raw):
        for key in _EXPLICIT_COMMAND_KEYS:
            val = mapping.get(key)
            if isinstance(val, str) and val.strip():
                return val.strip()
    name = str(tool_call.get("name") or "").strip().lower()
    if (not name or name in _SHELL_TOOL_NAMES) and not _is_workflow_tool_call(tool_call):
        return str(tool_call.get("title") or "").strip()
    return ""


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
    "momo-agent-acp",
    "oauth_creds.json",
    "google_accounts.json",
    ".ssh",
    ".gnupg",
    ".aws",
    ".netrc",
    "keychain",
    "keychains",
    "cookies.sqlite",
    "cookies.binarycookies",
    "id_rsa",
    "id_ed25519",
    "id_ecdsa",
    "id_dsa",
    "authorized_keys",
})

_SAFE_ENV_TEMPLATES = frozenset({
    ".env.example",
    ".env.sample",
    ".env.template",
})

_SENSITIVE_KEY_PREFIXES = ("id_rsa", "id_ed25519", "id_ecdsa", "id_dsa")
_AGY_SENSITIVE_CLI_ENTRIES = frozenset({"settings.json", "daemon", "momo-agent-acp"})
_RELAY_IDENTITY_FILE_RE = re.compile(r"^relay-[0-9a-f]{24}\.json$", re.IGNORECASE)


def _is_sensitive_path(path_str: str, *, base_cwd: Path | None = None) -> bool:
    try:
        candidate = Path(_normalize_candidate_path(path_str)).expanduser()
        if not candidate.is_absolute() and base_cwd is not None:
            candidate = base_cwd / candidate
        resolved = Path(os.path.realpath(str(candidate)))
    except (OSError, ValueError):
        return True
    parts_lower = tuple(part.lower() for part in resolved.parts)
    for idx, part_lower in enumerate(parts_lower):
        if part_lower in _SENSITIVE_PATH_PARTS:
            return True
        if part_lower.startswith(".env.") and part_lower not in _SAFE_ENV_TEMPLATES:
            return True
        if part_lower.startswith(_SENSITIVE_KEY_PREFIXES):
            return True
        if (
            part_lower == "antigravity-cli"
            and idx > 0
            and parts_lower[idx - 1] == ".gemini"
            and idx + 1 < len(parts_lower)
            and parts_lower[idx + 1] in _AGY_SENSITIVE_CLI_ENTRIES
        ):
            return True
        if (
            part_lower == "connectors"
            and idx + 1 < len(parts_lower)
            and parts_lower[idx + 1] == "config.json"
        ):
            return True
    name_lower = resolved.name.lower()
    if name_lower.endswith((".pem", ".key", ".p12", ".keychain", ".keychain-db")):
        return True
    if _RELAY_IDENTITY_FILE_RE.match(name_lower):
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
    except (OSError, ValueError):
        return True
    return ".git" in {p.lower() for p in resolved.parts}


def _compile_raw_sensitive_target_re() -> re.Pattern[str]:
    dot_parts = sorted((p for p in _SENSITIVE_PATH_PARTS if p.startswith(".")), key=len, reverse=True)
    plain_parts = sorted((p for p in _SENSITIVE_PATH_PARTS if not p.startswith(".")), key=len, reverse=True)
    branches: list[str] = []
    dot_alt = "|".join(re.escape(p) for p in (*dot_parts, ".git"))
    branches.append(rf"(?<![A-Za-z0-9_.-])(?:{dot_alt})(?![A-Za-z0-9_])")
    if plain_parts:
        plain_alt = "|".join(re.escape(p) for p in plain_parts)
        branches.append(rf"(?<![A-Za-z0-9_])(?:{plain_alt})(?![A-Za-z0-9_])")
    branches.append(r"(?<![A-Za-z0-9_])id_(?:rsa|ed25519|ecdsa|dsa)")
    branches.append(r"antigravity-cli[/\\]+(?:settings\.json|daemon(?![A-Za-z0-9_]))")
    branches.append(r"connectors[/\\]+config\.json(?![A-Za-z0-9_])")
    branches.append(r"(?<![A-Za-z0-9_])relay-[0-9a-f]{24}\.json(?![A-Za-z0-9_])")
    branches.append(r"[/\\]cookies(?![A-Za-z0-9_])")
    branches.append(r"\.(?:pem|key|p12|keychain(?:-db)?)(?![A-Za-z0-9_])")
    return re.compile("|".join(branches), re.IGNORECASE)


_RAW_SENSITIVE_TARGET_RE = _compile_raw_sensitive_target_re()
_RAW_QUOTE_BACKSLASH_RE = re.compile(r"['\"\\]")
_AGY_CLI_DIR_RE = re.compile(r"(?<![A-Za-z0-9_])antigravity-cli(?![A-Za-z0-9_])", re.IGNORECASE)
_AGY_CLI_SENSITIVE_ENTRY_RE = re.compile(r"(?<![A-Za-z0-9_])(?:settings\.json|daemon)(?![A-Za-z0-9_])", re.IGNORECASE)
_CONNECTORS_DIR_RE = re.compile(r"(?<![A-Za-z0-9_])connectors(?![A-Za-z0-9_])", re.IGNORECASE)
_CONFIG_JSON_RE = re.compile(r"(?<![A-Za-z0-9_])config\.json(?![A-Za-z0-9_])", re.IGNORECASE)
_SINGLE_QUOTED_RE = re.compile(r"'([^'\r\n]+)'")
_DOUBLE_QUOTED_RE = re.compile(r'"([^"\r\n]+)"')
_BACKTICK_QUOTED_RE = re.compile(r"`([^`\r\n]+)`")
_CMD_PATH_TOKEN_RE = re.compile(r"""[^\s;|&<>()\[\]{}'"`=,;:]+""")

_MACOS_SECURITY_ALWAYS_SENSITIVE_SUBCMDS = frozenset({
    "find-generic-password",
    "find-internet-password",
    "find-certificate",
    "find-identity",
    "dump-keychain",
    "unlock-keychain",
    "show-keychain-info",
    "export-smartcard",
    "add-generic-password",
    "add-internet-password",
    "delete-generic-password",
    "delete-internet-password",
    "set-keychain-password",
    "get-keychain-path",
    "list-keychains",
    "login-keychain",
    "default-keychain",
})
_MACOS_SECURITY_ALL_SENSITIVE_SUBCMDS = _MACOS_SECURITY_ALWAYS_SENSITIVE_SUBCMDS | frozenset({
    "export",
    "import",
    "find-key",
})
_MACOS_SECURITY_SUBCMD_RE = re.compile(
    r"(?<![A-Za-z0-9_-])(?:"
    + "|".join(re.escape(s) for s in sorted(_MACOS_SECURITY_ALWAYS_SENSITIVE_SUBCMDS, key=len, reverse=True))
    + r")(?![A-Za-z0-9_-])",
    re.IGNORECASE,
)
_MACOS_SECURITY_ARRAY_CALL_RE = re.compile(
    r"""['"](?:[^'"]*[/\\])?security['"]\s*,\s*(?:['"]-[a-zA-Z]+['"]\s*,\s*)*['"](?:"""
    + "|".join(re.escape(s) for s in sorted(_MACOS_SECURITY_ALL_SENSITIVE_SUBCMDS, key=len, reverse=True))
    + r""")['"]""",
    re.IGNORECASE,
)

_MOMO_DATA_DISK_MARKERS = frozenset({
    "api-key",
    "momo-bridge.json",
    "momo-agent-acp",
    "oauth_creds.json",
    "google_accounts.json",
})
_GENERIC_SENSITIVE_GLOB_TARGETS = (
    "api-key",
    "auth.json",
    "momo-bridge.json",
    "oauth_creds.json",
    "google_accounts.json",
    "id_rsa",
    "id_ed25519",
    "id_ecdsa",
    "id_dsa",
    ".env",
    ".env.local",
    ".netrc",
    "server.pem",
    "server.key",
    "cert.p12",
    "login.keychain-db",
    "relay-0123456789abcdef01234567.json",
)
_BENIGN_GLOB_DECOYS = (
    "readme.md",
    "notes.txt",
    "app.py",
    "index.ts",
    "data.json",
    "config.yaml",
    "output.txt",
    "file.log",
    ".gitignore",
)
_SHELL_WRAPPER_CMDS = frozenset({"env", "command", "nohup", "nice", "time", "sudo", "xargs"})
_SHELL_DIR_INSPECT_CMDS = frozenset({"ls", "tree", "dir", "du", "stat"})
_SHELL_PATTERN_SEARCH_CMDS = frozenset({"grep", "egrep", "fgrep", "rg", "ag", "ack"})
_SHELL_ALWAYS_RECURSIVE_OR_ARCHIVE_CMDS = frozenset({
    "rg",
    "ag",
    "ack",
    "find",
    "fd",
    "tree",
    "du",
    "tar",
    "zip",
    "rsync",
    "ditto",
    "pax",
    "cpio",
    "7z",
    "rar",
    "jar",
})
_SHELL_RECURSIVE_OR_ARCHIVE_CMDS = _SHELL_ALWAYS_RECURSIVE_OR_ARCHIVE_CMDS | frozenset({
    "grep",
    "egrep",
    "fgrep",
    "cp",
    "mv",
    "scp",
})
_SEARCH_VALUE_FLAGS = frozenset({
    "-e",
    "-f",
    "-m",
    "-A",
    "-B",
    "-C",
    "-g",
    "-t",
    "-T",
    "-M",
    "-d",
    "--regexp",
    "--file",
    "--max-count",
    "--glob",
    "--iglob",
    "--type",
    "--type-not",
    "--include",
    "--exclude",
    "--exclude-dir",
    "--exclude-from",
    "--devices",
    "--directories",
})
_GLOB_META_CHARS = ("*", "?", "[")
_MAX_GLOB_EXPANSION_HITS = 512
_MAX_WORKFLOW_SCRIPT_BYTES = 4 * 1024 * 1024
_PROFILE_DIR_RE = re.compile(r"(?<![A-Za-z0-9_])profile(?![A-Za-z0-9_])", re.IGNORECASE)
_CONFIG_YAML_RE = re.compile(r"(?<![A-Za-z0-9_])config\.yaml(?![A-Za-z0-9_])", re.IGNORECASE)
_PURE_READONLY_CONFIG_CMDS = frozenset({"cat", "head", "tail", "wc", "stat", "file", "less", "more", "grep", "rg"})


def _canonical_home_and_data(
    data_dir: Path | None,
    home_dir: Path | None,
) -> tuple[Path, Path | None]:
    base_home = Path(home_dir).expanduser() if home_dir is not None else Path.home()
    home_real = Path(os.path.realpath(str(base_home)))
    data_real = Path(os.path.realpath(str(Path(data_dir).expanduser()))) if data_dir is not None else None
    return home_real, data_real


def _resolve_real_path(path_str: str, *, base_cwd: Path | None = None) -> Path | None:
    norm = _normalize_candidate_path(path_str)
    if not norm or "\x00" in norm:
        return None
    try:
        cand = Path(norm).expanduser()
        if not cand.is_absolute() and base_cwd is not None:
            cand = base_cwd / cand
        if not cand.is_absolute():
            return None
        return Path(os.path.realpath(str(cand)))
    except (OSError, ValueError):
        return None


def _dir_has_momo_data_markers(dir_real: Path) -> bool:
    try:
        if not dir_real.is_dir():
            return False
        for marker in _MOMO_DATA_DISK_MARKERS:
            if os.path.lexists(str(dir_real / marker)):
                return True
        if os.path.lexists(str(dir_real / "connectors" / "config.json")):
            return True
    except OSError:
        return False
    return False


def _credential_container_expected_entries(
    dir_real: Path,
    *,
    data_real: Path | None,
    home_real: Path,
) -> tuple[str, ...] | None:
    """Return sensitive entry names if `dir_real` is a known credential container directory."""
    if _is_sensitive_path(str(dir_real)):
        return ("*",)
    if data_real is not None:
        if dir_real == data_real:
            return ("api-key", "auth.json", "momo-bridge.json", ".env", ".env.local", "connectors", "profile", "access")
        if dir_real == data_real / "connectors":
            return ("config.json",)
        if dir_real == data_real / "profile":
            return (".env", ".env.local", ".env.production", "api-key", "auth.json")
        if dir_real == data_real / "access":
            return ("relay-0123456789abcdef01234567.json",)

    parts_lower = tuple(p.lower() for p in dir_real.parts)
    if dir_real == home_real / ".gemini" or (len(parts_lower) >= 1 and parts_lower[-1] == ".gemini"):
        return ("oauth_creds.json", "google_accounts.json", "antigravity-cli")
    if dir_real == home_real / ".gemini" / "antigravity-cli" or (
        len(parts_lower) >= 2 and parts_lower[-2:] == (".gemini", "antigravity-cli")
    ):
        return ("settings.json", "daemon", "momo-agent-acp")

    if _dir_has_momo_data_markers(dir_real):
        return (
            "api-key",
            "auth.json",
            "momo-bridge.json",
            ".env",
            ".env.local",
            "connectors",
            "profile",
            "access",
            "oauth_creds.json",
            "google_accounts.json",
            "momo-agent-acp",
        )
    name_lower = dir_real.name.lower()
    if name_lower == "connectors" and (
        os.path.lexists(str(dir_real / "config.json")) or _dir_has_momo_data_markers(dir_real.parent)
    ):
        return ("config.json",)
    if name_lower == "profile" and _dir_has_momo_data_markers(dir_real.parent):
        return (".env", ".env.local", ".env.production", "api-key", "auth.json")
    if name_lower == "access" and _dir_has_momo_data_markers(dir_real.parent):
        return ("relay-0123456789abcdef01234567.json",)
    return None


def _is_credential_container_dir(
    path_str: str,
    *,
    base_cwd: Path | None = None,
    data_dir: Path | None = None,
    home_dir: Path | None = None,
) -> bool:
    dir_real = _resolve_real_path(path_str, base_cwd=base_cwd)
    if dir_real is None:
        return False
    home_real, data_real = _canonical_home_and_data(data_dir, home_dir)
    return _credential_container_expected_entries(dir_real, data_real=data_real, home_real=home_real) is not None


def _is_broad_credential_ancestor_dir(
    path_str: str,
    *,
    base_cwd: Path | None = None,
    data_dir: Path | None = None,
    home_dir: Path | None = None,
) -> bool:
    """True for broad ancestors (`~`, `/`, `/Users`, or `~/Library/...` ancestors of `<data>`) unsafe to traverse recursively."""
    dir_real = _resolve_real_path(path_str, base_cwd=base_cwd)
    if dir_real is None:
        return False
    home_real, data_real = _canonical_home_and_data(data_dir, home_dir)
    if dir_real == Path(dir_real.anchor):
        return True
    if dir_real == home_real or home_real.is_relative_to(dir_real):
        return True
    if (
        data_real is not None
        and data_real != dir_real
        and data_real.is_relative_to(dir_real)
        and dir_real.is_relative_to(home_real)
    ):
        return True
    return False


def _is_policy_config_path(
    path_str: str,
    *,
    base_cwd: Path | None = None,
    data_dir: Path | None = None,
) -> bool:
    """True when `path_str` resolves to MoMo's `<data>/profile/config.yaml` (preventing `confirm_destructive` self-escalation)."""
    resolved = _resolve_real_path(path_str, base_cwd=base_cwd)
    if resolved is None:
        return False
    if data_dir is not None:
        cfg_real = Path(os.path.realpath(str(Path(data_dir).expanduser() / "profile" / "config.yaml")))
        if resolved == cfg_real:
            return True
    if len(resolved.parts) >= 2 and resolved.parts[-2].lower() == "profile" and resolved.parts[-1].lower() == "config.yaml":
        if data_dir is None or _dir_has_momo_data_markers(resolved.parent.parent):
            return True
    return False


def _command_mutates_policy_config(
    cmd: str,
    *,
    base_cwd: Path | None = None,
    data_dir: Path | None = None,
) -> bool:
    """Best-effort detection of shell commands that could mutate `<data>/profile/config.yaml` in `confirm_destructive` mode."""
    if not cmd:
        return False
    unquoted = _RAW_QUOTE_BACKSLASH_RE.sub("", cmd)
    touches_cfg = bool(
        (_PROFILE_DIR_RE.search(cmd) and _CONFIG_YAML_RE.search(cmd))
        or (_PROFILE_DIR_RE.search(unquoted) and _CONFIG_YAML_RE.search(unquoted))
    )
    if not touches_cfg:
        anchored_base = _anchor_dir(base_cwd) if base_cwd is not None else None
        effective_cwds = _extract_cd_cwds(cmd, anchored_base)
        check_cwds: tuple[Path | None, ...] = tuple(effective_cwds) if effective_cwds else (None,)
        tokens: list[str] = []
        with contextlib.suppress(ValueError):
            tokens = shlex.split(cmd)
        scan_items: list[str] = list(tokens)
        for src in (cmd, *tokens):
            for pat in (_SINGLE_QUOTED_RE, _DOUBLE_QUOTED_RE, _BACKTICK_QUOTED_RE, _CMD_PATH_TOKEN_RE):
                scan_items.extend(pat.findall(src))
        for raw_tok in scan_items:
            tok = raw_tok.strip().lstrip("@")
            if not tok or (tok.startswith("-") and "/" not in tok and "\\" not in tok):
                continue
            for cwd in check_cwds:
                if _is_policy_config_path(tok, base_cwd=cwd, data_dir=data_dir):
                    touches_cfg = True
                    break
            if touches_cfg:
                break
    if not touches_cfg:
        return False

    ok, single_tokens, _ = _tokenize_single_shell_command(cmd)
    if ok and single_tokens:
        exe = Path(single_tokens[0]).name.lower()
        if exe in _PURE_READONLY_CONFIG_CMDS:
            return False
    return True


def _matches_sensitive_compound(text: str) -> bool:
    if _AGY_CLI_DIR_RE.search(text) and _AGY_CLI_SENSITIVE_ENTRY_RE.search(text):
        return True
    if _CONNECTORS_DIR_RE.search(text) and _CONFIG_JSON_RE.search(text):
        return True
    if _MACOS_SECURITY_SUBCMD_RE.search(text) or _MACOS_SECURITY_ARRAY_CALL_RE.search(text):
        return True
    return False


def _raw_command_touches_sensitive_target(cmd: str) -> bool:
    """Return True if raw command text (or quote/backslash-normalized text) references a sensitive target, Keychain CLI, or `.git`."""
    if not cmd:
        return False
    if _RAW_SENSITIVE_TARGET_RE.search(cmd) or _matches_sensitive_compound(cmd):
        return True
    unquoted = _RAW_QUOTE_BACKSLASH_RE.sub("", cmd)
    return unquoted != cmd and bool(_RAW_SENSITIVE_TARGET_RE.search(unquoted) or _matches_sensitive_compound(unquoted))


def _strip_shell_command_prefixes(tokens: Sequence[str]) -> list[str]:
    """Strip leading `KEY=VAL` env assignments and transparent wrappers (`env`, `command`, `nohup`, `nice`, `time`, `sudo`, `xargs`)."""
    idx = 0
    n = len(tokens)
    while idx < n:
        tok = tokens[idx]
        if "=" in tok and not tok.startswith("-") and tok.split("=", 1)[0].isidentifier():
            idx += 1
            continue
        base = Path(_RAW_QUOTE_BACKSLASH_RE.sub("", tok)).name.lower()
        if base in _SHELL_WRAPPER_CMDS:
            idx += 1
            while idx < n and tokens[idx].startswith("-"):
                flag = tokens[idx]
                idx += 1
                if base == "env" and flag in ("-u", "-C", "-S"):
                    idx += 1
                elif base == "nice" and flag == "-n":
                    idx += 1
                elif base == "sudo" and flag in ("-u", "-g", "-C", "-p"):
                    idx += 1
                elif base == "xargs" and flag in ("-I", "-L", "-n", "-P", "-d", "-E"):
                    idx += 1
            continue
        break
    return list(tokens[idx:])


def _segment_invokes_macos_security(cmd_tokens: Sequence[str]) -> bool:
    """Detect macOS `security` / `/usr/bin/security` CLI Keychain extraction or unlock subcommands."""
    if not cmd_tokens:
        return False
    exe = Path(_RAW_QUOTE_BACKSLASH_RE.sub("", cmd_tokens[0])).name.lower()
    if exe != "security":
        return False
    idx = 1
    n = len(cmd_tokens)
    while idx < n:
        tok = _RAW_QUOTE_BACKSLASH_RE.sub("", cmd_tokens[idx]).strip()
        if not tok:
            idx += 1
            continue
        if tok == "-i":
            return True
        if tok == "-p":
            idx += 2
            continue
        if tok.startswith("-"):
            idx += 1
            continue
        return tok.lower() in _MACOS_SECURITY_ALL_SENSITIVE_SUBCMDS
    return False


def _wildcard_token_touches_sensitive(
    pat_str: str,
    *,
    base_cwd: Path | None,
    data_dir: Path | None,
    home_dir: Path | None,
) -> bool:
    """Detect shell wildcard tokens (`*`, `?`, `[`) that expand to or statically match sensitive credentials."""
    norm = _normalize_candidate_path(pat_str)
    if not norm or "\x00" in norm or not any(ch in norm for ch in _GLOB_META_CHARS):
        return False
    try:
        expanded = os.path.expanduser(norm)
    except (OSError, ValueError):
        return True

    full_pat: str | None = None
    if os.path.isabs(expanded):
        full_pat = os.path.normpath(expanded)
    elif base_cwd is not None:
        full_pat = os.path.normpath(os.path.join(str(base_cwd), expanded))

    home_real, data_real = _canonical_home_and_data(data_dir, home_dir)

    if full_pat is not None:
        parts = Path(full_pat).parts
        first_glob_idx = next((i for i, part in enumerate(parts) if any(ch in part for ch in _GLOB_META_CHARS)), -1)
        if first_glob_idx >= 0:
            static_prefix = Path(*parts[:first_glob_idx]) if first_glob_idx > 0 else None
            glob_tail = parts[first_glob_idx:]
            if static_prefix is not None:
                if _is_sensitive_path(str(static_prefix)):
                    return True
                prefix_real = _resolve_real_path(str(static_prefix))
                if prefix_real is not None:
                    entries = _credential_container_expected_entries(prefix_real, data_real=data_real, home_real=home_real)
                    if entries is not None:
                        if "**" in glob_tail or entries == ("*",):
                            return True
                        first_glob = glob_tail[0].lower()
                        if any(fnmatch.fnmatchcase(e.lower(), first_glob) for e in entries):
                            return True
                    if _is_broad_credential_ancestor_dir(str(prefix_real), data_dir=data_dir, home_dir=home_dir):
                        if "**" in glob_tail:
                            return True
                        if prefix_real == home_real:
                            first_glob = glob_tail[0].lower()
                            if any(
                                fnmatch.fnmatchcase(h_entry, first_glob)
                                for h_entry in (".ssh", ".aws", ".gnupg", ".gemini", ".netrc", "library")
                            ):
                                return True

        # Disk glob expansion (bounded so broad recursive globs cannot hang).
        with contextlib.suppress(OSError, ValueError):
            for hit_idx, hit in enumerate(glob.iglob(full_pat, recursive=("**" in full_pat))):
                if hit_idx >= _MAX_GLOB_EXPANSION_HITS:
                    break
                if _is_sensitive_path(hit):
                    return True
                if "**" in full_pat and _is_credential_container_dir(hit, data_dir=data_dir, home_dir=home_dir):
                    return True

    # Generic sensitive-stem fallback (catches `api-k*`, `oauth_cred*`, `.env*`, `relay-*`, `*.pem` even off-disk).
    leaf = Path(full_pat or expanded).name.lower()
    if any(ch in leaf for ch in _GLOB_META_CHARS):
        if any(fnmatch.fnmatchcase(s, leaf) for s in _GENERIC_SENSITIVE_GLOB_TARGETS) and not any(
            fnmatch.fnmatchcase(b, leaf) for b in _BENIGN_GLOB_DECOYS
        ):
            return True
    return False


def _extract_shell_dir_cmd_targets(exe: str, args: Sequence[str]) -> tuple[bool, list[str]]:
    """Return `(is_recursive_or_archive, target_path_args)` for a directory/search/archive/copy command."""
    is_recursive = exe in _SHELL_ALWAYS_RECURSIVE_OR_ARCHIVE_CMDS
    targets: list[str] = []

    if exe in _SHELL_PATTERN_SEARCH_CMDS:
        has_explicit_pattern = False
        positionals: list[str] = []
        idx = 0
        end_of_opts = False
        while idx < len(args):
            tok = args[idx]
            if end_of_opts:
                positionals.append(tok)
                idx += 1
                continue
            if tok == "--":
                end_of_opts = True
                idx += 1
                continue
            if tok.startswith("-"):
                flag_name = tok.split("=", 1)[0]
                if flag_name in ("-r", "-R", "--recursive", "--dereference-recursive"):
                    is_recursive = True
                elif not tok.startswith("--") and any(ch in ("r", "R") for ch in tok[1:]):
                    is_recursive = True
                elif flag_name in ("-d", "--directories") and (
                    ("recurse" in tok.lower())
                    or (idx + 1 < len(args) and args[idx + 1].lower() == "recurse")
                ):
                    is_recursive = True
                if flag_name in ("-e", "-f", "--regexp", "--file"):
                    has_explicit_pattern = True
                if flag_name in _SEARCH_VALUE_FLAGS and "=" not in tok:
                    idx += 2
                    continue
                idx += 1
                continue
            positionals.append(tok)
            idx += 1
        targets = positionals if has_explicit_pattern else positionals[1:]
        return is_recursive, targets

    if exe == "tar":
        idx = 0
        if args and not args[0].startswith("-"):
            # BSD/GNU short cluster without leading dash, e.g. `tar cf - <data>`.
            opt_cluster = args[0]
            idx = 1
            if "f" in opt_cluster and idx < len(args):
                idx += 1
        while idx < len(args):
            tok = args[idx]
            if tok == "--":
                targets.extend(args[idx + 1 :])
                break
            if tok in ("-C", "--directory") and idx + 1 < len(args):
                targets.append(args[idx + 1])
                idx += 2
                continue
            if tok.startswith("--directory="):
                targets.append(tok.split("=", 1)[1])
                idx += 1
                continue
            if tok in ("-f", "--file") and idx + 1 < len(args):
                idx += 2
                continue
            if tok.startswith("-") and not tok.startswith("--") and tok.endswith("f") and idx + 1 < len(args):
                idx += 2
                continue
            if not tok.startswith("-") and tok != "-":
                targets.append(tok)
            idx += 1
        return True, targets

    idx = 0
    end_of_opts = False
    while idx < len(args):
        tok = args[idx]
        if end_of_opts:
            targets.append(tok)
            idx += 1
            continue
        if tok == "--":
            end_of_opts = True
            idx += 1
            continue
        if tok.startswith("-"):
            flag_name = tok.split("=", 1)[0]
            if exe in ("cp", "scp"):
                if flag_name in ("-r", "-R", "-a", "--recursive", "--archive") or (
                    not tok.startswith("--") and any(ch in ("r", "R", "a") for ch in tok[1:])
                ):
                    is_recursive = True
            elif exe == "ls":
                if flag_name in ("-R", "--recursive") or (not tok.startswith("--") and "R" in tok[1:]):
                    is_recursive = True
            if flag_name in ("-t", "--target-directory") and "=" not in tok and idx + 1 < len(args):
                targets.append(args[idx + 1])
                idx += 2
                continue
            if tok.startswith("--target-directory="):
                targets.append(tok.split("=", 1)[1])
                idx += 1
                continue
            idx += 1
            continue
        targets.append(tok)
        idx += 1
    return is_recursive, targets


def _split_shell_segments(cmd: str) -> list[str]:
    """Split a shell command on unquoted `;`, `|`, `||`, `&&`, and newlines while preserving quoted strings."""
    segments: list[str] = []
    cur: list[str] = []
    in_single = False
    in_double = False
    i = 0
    n = len(cmd)
    while i < n:
        ch = cmd[i]
        if in_single:
            cur.append(ch)
            if ch == "'":
                in_single = False
            i += 1
            continue
        if in_double:
            if ch == "\\" and i + 1 < n:
                cur.append(ch)
                cur.append(cmd[i + 1])
                i += 2
                continue
            cur.append(ch)
            if ch == '"':
                in_double = False
            i += 1
            continue
        if ch == "\\" and i + 1 < n:
            cur.append(ch)
            cur.append(cmd[i + 1])
            i += 2
            continue
        if ch == "'":
            in_single = True
            cur.append(ch)
            i += 1
            continue
        if ch == '"':
            in_double = True
            cur.append(ch)
            i += 1
            continue
        if ch in (";", "\n", "\r"):
            segments.append("".join(cur))
            cur.clear()
            i += 1
            continue
        if ch == "|":
            segments.append("".join(cur))
            cur.clear()
            i += 2 if (i + 1 < n and cmd[i + 1] == "|") else 1
            continue
        if ch == "&" and i + 1 < n and cmd[i + 1] == "&":
            segments.append("".join(cur))
            cur.clear()
            i += 2
            continue
        cur.append(ch)
        i += 1
    if cur:
        segments.append("".join(cur))
    return segments


def _extract_cd_cwds(cmd: str, base_cwd: Path | None) -> list[Path]:
    """Collect directories targeted by `cd` / `pushd` within shell segments to catch `cd <dir> && cat <file>`."""
    cwds: list[Path] = []
    if base_cwd is not None:
        cwds.append(_anchor_dir(base_cwd))
    cur_cwd = cwds[0] if cwds else None
    for segment in _split_shell_segments(cmd):
        seg = segment.strip()
        if not seg:
            continue
        try:
            tokens = shlex.split(seg)
        except ValueError:
            tokens = seg.split()
        cmd_tokens = _strip_shell_command_prefixes(tokens)
        if len(cmd_tokens) >= 2 and cmd_tokens[0] in ("cd", "pushd"):
            target = next((t for t in cmd_tokens[1:] if t not in ("--", "-L", "-P")), "")
            if target and target != "-":
                norm = _normalize_candidate_path(target)
                with contextlib.suppress(OSError, ValueError):
                    cand = Path(norm).expanduser()
                    if not cand.is_absolute() and cur_cwd is not None:
                        cand = cur_cwd / cand
                    if cand.is_absolute():
                        anchored = Path(os.path.abspath(str(cand)))
                        if anchored not in cwds:
                            cwds.append(anchored)
                        cur_cwd = anchored
    return cwds


def _command_touches_sensitive_path(
    cmd: str,
    *,
    base_cwd: Path | None = None,
    data_dir: Path | None = None,
    home_dir: Path | None = None,
    _depth: int = 0,
) -> bool:
    """Best-effort client-side detection of sensitive targets, Keychain CLIs, wildcards, and directory traversal."""
    if not cmd:
        return False
    if _raw_command_touches_sensitive_target(cmd):
        return True

    anchored_base = _anchor_dir(base_cwd) if base_cwd is not None else None
    effective_cwds: list[Path] = [anchored_base] if anchored_base is not None else []
    cur_cwd = anchored_base
    segment_wildcard_args: list[tuple[str, Path | None]] = []

    for segment in _split_shell_segments(cmd):
        seg = segment.strip()
        if not seg:
            continue
        try:
            seg_tokens = shlex.split(seg)
        except ValueError:
            seg_tokens = seg.split()
        cmd_tokens = _strip_shell_command_prefixes(seg_tokens)
        if not cmd_tokens:
            continue

        exe_raw = cmd_tokens[0]
        if exe_raw in ("cd", "pushd") and len(cmd_tokens) >= 2:
            target = next((t for t in cmd_tokens[1:] if t not in ("--", "-L", "-P")), "")
            if target and target != "-":
                norm = _normalize_candidate_path(target)
                with contextlib.suppress(OSError, ValueError):
                    cand = Path(norm).expanduser()
                    if not cand.is_absolute() and cur_cwd is not None:
                        cand = cur_cwd / cand
                    if cand.is_absolute():
                        anchored = Path(os.path.abspath(str(cand)))
                        if _is_sensitive_path(str(anchored)):
                            return True
                        if anchored not in effective_cwds:
                            effective_cwds.append(anchored)
                        cur_cwd = anchored
            continue

        if _segment_invokes_macos_security(cmd_tokens):
            return True

        exe = Path(_RAW_QUOTE_BACKSLASH_RE.sub("", exe_raw)).name.lower()
        if _depth < 2 and exe in ("sh", "bash", "zsh", "dash", "ksh"):
            for c_idx in range(1, len(cmd_tokens) - 1):
                flag_tok = cmd_tokens[c_idx]
                if flag_tok == "-c" or (
                    flag_tok.startswith("-") and not flag_tok.startswith("--") and flag_tok.endswith("c")
                ):
                    if _command_touches_sensitive_path(
                        cmd_tokens[c_idx + 1],
                        base_cwd=cur_cwd,
                        data_dir=data_dir,
                        home_dir=home_dir,
                        _depth=_depth + 1,
                    ):
                        return True
                    break

        for arg_tok in cmd_tokens[1:]:
            if any(ch in arg_tok for ch in _GLOB_META_CHARS) and not (
                arg_tok.startswith("-") and "/" not in arg_tok and "\\" not in arg_tok
            ):
                segment_wildcard_args.append((arg_tok, cur_cwd))

        if exe in (_SHELL_DIR_INSPECT_CMDS | _SHELL_RECURSIVE_OR_ARCHIVE_CMDS):
            is_recursive, dir_targets = _extract_shell_dir_cmd_targets(exe, cmd_tokens[1:])
            if not dir_targets and cur_cwd is not None and exe in (
                _SHELL_DIR_INSPECT_CMDS | _SHELL_PATTERN_SEARCH_CMDS | frozenset({"find", "fd", "tar"})
            ):
                dir_targets = [str(cur_cwd)]
            for target_arg in dir_targets:
                if _is_credential_container_dir(
                    target_arg,
                    base_cwd=cur_cwd,
                    data_dir=data_dir,
                    home_dir=home_dir,
                ):
                    return True
                if is_recursive and _is_broad_credential_ancestor_dir(
                    target_arg,
                    base_cwd=cur_cwd,
                    data_dir=data_dir,
                    home_dir=home_dir,
                ):
                    return True

    for pat_tok, pat_cwd in segment_wildcard_args:
        if _wildcard_token_touches_sensitive(
            pat_tok,
            base_cwd=pat_cwd,
            data_dir=data_dir,
            home_dir=home_dir,
        ):
            return True

    shlex_tokens: list[str] = []
    with contextlib.suppress(ValueError):
        shlex_tokens = shlex.split(cmd)

    # Scan BOTH raw command text AND unescaped shlex tokens so escaped inner quotes
    # (e.g. `python3 -c "print(open(\"/.../Application Support/.../sym\").read())"`) keep spaces intact.
    candidates: list[str] = list(shlex_tokens)
    scan_sources = (cmd, *shlex_tokens)
    for src in scan_sources:
        for pattern in (_SINGLE_QUOTED_RE, _DOUBLE_QUOTED_RE, _BACKTICK_QUOTED_RE, _CMD_PATH_TOKEN_RE):
            candidates.extend(pattern.findall(src))

    check_cwds: tuple[Path | None, ...] = tuple(effective_cwds) if effective_cwds else (None,)
    seen: set[str] = set()
    for raw_tok in candidates:
        tok = raw_tok.strip()
        if not tok:
            continue
        expanded_tokens = [tok]
        if "=" in tok and tok.startswith("-"):
            rhs = tok.split("=", 1)[1].strip()
            if rhs:
                expanded_tokens.append(rhs)
        for item in expanded_tokens:
            cleaned = item.lstrip("@")
            if not cleaned or cleaned in seen:
                continue
            seen.add(cleaned)
            if cleaned.startswith("-") and "/" not in cleaned and "\\" not in cleaned:
                continue
            norm = _normalize_candidate_path(cleaned)
            if not norm or "\x00" in norm:
                continue
            has_path_syntax = (
                "/" in norm
                or "\\" in norm
                or cleaned.startswith(("~", "."))
                or cleaned.lower().startswith("file://")
            )
            if has_path_syntax and any(ch in norm for ch in _GLOB_META_CHARS):
                for cwd in check_cwds:
                    if _wildcard_token_touches_sensitive(
                        cleaned,
                        base_cwd=cwd,
                        data_dir=data_dir,
                        home_dir=home_dir,
                    ):
                        return True
            for cwd in check_cwds:
                try:
                    cand = Path(norm).expanduser()
                    if not cand.is_absolute() and cwd is not None:
                        cand = cwd / cand
                except (OSError, ValueError):
                    return True
                looks_like_path = has_path_syntax or (
                    cand.is_absolute()
                    and (os.path.lexists(str(cand)) or cleaned.lower() in ("config.json", "settings.json"))
                )
                if looks_like_path and _is_sensitive_path(cleaned, base_cwd=cwd):
                    return True
    return False


_SAFE_AGY_SESSION_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")


def _verify_no_symlink_inside_root(
    root_real: Path,
    rel_parts: tuple[str, ...],
    *,
    allow_dir: bool = False,
) -> bool:
    """Verify every existing component under `root_real` via dir_fd + O_NOFOLLOW (zero symlink escape)."""
    if any(part in ("", ".", "..") for part in rel_parts):
        return False
    if not rel_parts and not allow_dir:
        return False
    if not os.path.lexists(str(root_real)):
        return True
    try:
        root_st = os.lstat(str(root_real))
    except OSError:
        return False
    if stat.S_ISLNK(root_st.st_mode) or not stat.S_ISDIR(root_st.st_mode):
        return False
    if not rel_parts:
        return allow_dir

    o_nofollow = getattr(os, "O_NOFOLLOW", 0)
    o_directory = getattr(os, "O_DIRECTORY", 0)
    try:
        dir_fd = os.open(str(root_real), os.O_RDONLY | o_directory | o_nofollow)
    except OSError:
        return False
    try:
        last_idx = len(rel_parts) - 1
        for idx, part in enumerate(rel_parts):
            try:
                st = os.stat(part, dir_fd=dir_fd, follow_symlinks=False)
            except FileNotFoundError:
                return True
            except OSError:
                return False
            if stat.S_ISLNK(st.st_mode):
                return False
            if idx < last_idx:
                if not stat.S_ISDIR(st.st_mode):
                    return False
                try:
                    next_fd = os.open(part, os.O_RDONLY | o_directory | o_nofollow, dir_fd=dir_fd)
                except OSError:
                    return False
                os.close(dir_fd)
                dir_fd = next_fd
            else:
                if stat.S_ISDIR(st.st_mode):
                    if not allow_dir:
                        return False
                    try:
                        check_fd = os.open(part, os.O_RDONLY | o_directory | o_nofollow, dir_fd=dir_fd)
                        os.close(check_fd)
                    except OSError:
                        return False
                elif stat.S_ISREG(st.st_mode):
                    try:
                        check_fd = os.open(part, os.O_RDONLY | o_nofollow, dir_fd=dir_fd)
                        os.close(check_fd)
                    except OSError:
                        return False
                else:
                    return False
        return True
    finally:
        os.close(dir_fd)


def _is_safe_agy_runtime_cache_read(
    path_str: str,
    *,
    base_cwd: Path | None = None,
    home_dir: Path | None = None,
    session_id: str = "",
    allow_mcp_dir: bool = False,
) -> bool:
    """Allow strictly scoped read-only file access to AGY's `mcp/momo/` and current session `brain/<session_id>/`.

    - `mcp/momo/`: regular files inside `mcp/momo/` (and `mcp/momo` directory itself ONLY when `allow_mcp_dir=True`).
    - `brain/<session_id>/`: ONLY when `session_id` is a valid single-segment ACP session ID, and ONLY regular
      files inside `brain/<session_id>/` (never `brain/` root, never other sessions, never directories).
    - Rejects `~/.gemini/antigravity-cli/momo-agent-acp/`, `settings.json`, `daemon/`, credentials under
      `~/.gemini/`, sensitive filenames, and any symlink component via `dir_fd` + `O_NOFOLLOW`.
    """
    raw = _normalize_candidate_path(path_str)
    if not raw or "\x00" in raw:
        return False
    if _is_sensitive_path(raw, base_cwd=base_cwd):
        return False
    try:
        candidate = Path(raw).expanduser()
        if ".." in candidate.parts:
            return False
        if not candidate.is_absolute() and base_cwd is not None:
            candidate = base_cwd / candidate
        if not candidate.is_absolute():
            return False
        cand_abs = Path(os.path.abspath(str(candidate)))
        resolved_target = Path(os.path.realpath(str(candidate)))
    except (OSError, ValueError):
        return False
    if _is_sensitive_path(str(resolved_target)):
        return False

    base_home = Path(home_dir).expanduser() if home_dir is not None else Path.home()
    try:
        home_abs = Path(os.path.abspath(str(base_home)))
        home_real = Path(os.path.realpath(str(base_home)))
    except (OSError, ValueError):
        return False

    gemini_dir = home_real / ".gemini"
    cli_dir = gemini_dir / "antigravity-cli"
    for ancestor in (gemini_dir, cli_dir):
        if os.path.lexists(str(ancestor)) and ancestor.is_symlink():
            return False

    allowed_specs: list[tuple[tuple[str, ...], bool]] = [
        (("mcp", "momo"), allow_mcp_dir),
    ]
    sid = str(session_id or "").strip()
    if sid and _SAFE_AGY_SESSION_ID_RE.match(sid) and not allow_mcp_dir:
        allowed_specs.append((("brain", sid), False))

    for sub_parts, allow_dir in allowed_specs:
        # Ensure no intermediate prefix (`mcp`, `brain`, `mcp/momo`, `brain/<sid>`) is a symlink.
        prefix_ok = True
        walk_dir = cli_dir
        for seg in sub_parts:
            walk_dir = walk_dir / seg
            if os.path.lexists(str(walk_dir)) and walk_dir.is_symlink():
                prefix_ok = False
                break
        if not prefix_ok:
            continue

        abs_root = home_abs.joinpath(".gemini", "antigravity-cli", *sub_parts)
        real_root = cli_dir.joinpath(*sub_parts)
        if resolved_target != real_root and not resolved_target.is_relative_to(real_root):
            continue
        if cand_abs == real_root or cand_abs.is_relative_to(real_root):
            rel_parts = cand_abs.relative_to(real_root).parts
        elif cand_abs == abs_root or cand_abs.is_relative_to(abs_root):
            rel_parts = cand_abs.relative_to(abs_root).parts
        else:
            # Candidate only reached `real_root` via a symlink located outside the cache root.
            continue
        if _verify_no_symlink_inside_root(real_root, rel_parts, allow_dir=allow_dir):
            return True
    return False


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

# Strictly non-mutating MoMo MCP tools safe for ambient triage & general read-only tokens.
# Note: `momo_read_daily_evidence` mutates `daily_review_pages.seen` / `checkpoint_page`
# and MUST ONLY be exposed to active `momo-review-*` Dream sessions via `DREAM_MCP_READ_TOOLS`.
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
    "momo_phone_context",
    "momo_recording_reference",
    "momo_list_today_todos",
    "momo_pim_read",
})

DREAM_MCP_READ_TOOLS: frozenset[str] = frozenset({
    "momo_read_daily_evidence",
    "momo_list_notebooks",
    "momo_read_notebook",
    "momo_list_recordings",
    "momo_read_recording",
    "momo_search_recordings",
    "momo_list_connector_activity",
    "momo_list_people_roster",
    "momo_session_search",
    "momo_phone_context",
    "momo_search_memory",
    "momo_read_memory_evidence",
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


# Strict full-flag allowlists for every `momo_cli.py` subcommand: (value_flags, bool_flags).
# Any unknown or abbreviated `-*` option token (e.g. `--act`, `--ru`, `--reg`, `--int`) is rejected!
_READONLY_MOMO_CLI_SPECS: dict[str, tuple[frozenset[str], frozenset[str]]] = {
    "recordings": (frozenset({"--after", "--limit"}), frozenset()),
    "recording": (frozenset({"--revision", "--offset", "--location-offset", "--limit"}), frozenset()),
    "recording-reference": (frozenset({"--offset", "--limit"}), frozenset()),
    "search": (frozenset({"--limit", "--alternative-query"}), frozenset()),
    "search-memory": (frozenset({"--alternative-query", "--kind", "--limit"}), frozenset()),
    "read-memory-evidence": (frozenset({"--revision", "--offset", "--limit"}), frozenset()),
    "situation": (frozenset(), frozenset()),
    "phone-context": (frozenset({"--kind", "--after", "--limit"}), frozenset()),
    "health": (frozenset({"--category", "--after", "--limit"}), frozenset()),
    "conversation": (frozenset({"--limit"}), frozenset()),
    "memories": (frozenset({"--after", "--limit"}), frozenset()),
}

_WRITE_MOMO_CLI_SPECS: dict[str, tuple[frozenset[str], frozenset[str]]] = {
    "save-result": (frozenset({"--revision", "--title", "--text"}), frozenset()),
    "remember": (frozenset({"--target"}), frozenset()),
    "forget": (frozenset(), frozenset()),
    "exclude-speaker": (frozenset({"--source-id", "--span-ids", "--recorded-from"}), frozenset()),
    "relabel-speakers": (
        frozenset({"--from-speaker", "--span-ids", "--scope", "--reason", "--importance", "--benefit", "--supporting-source"}),
        frozenset({"--is-owner"}),
    ),
    "web-search": (frozenset({"--limit"}), frozenset()),
    "web-extract": (frozenset({"--char-limit"}), frozenset()),
    "life-illustrations": (frozenset({"--after", "--limit", "--regenerate"}), frozenset()),
    "briefing": (frozenset(), frozenset({"--regenerate"})),
    "dream": (frozenset(), frozenset({"--run"})),
    "pulse-config": (frozenset({"--interval-minutes", "--quiet-enabled", "--quiet-start", "--quiet-end"}), frozenset()),
    "weekly-wrapped": (
        frozenset({"--start", "--end", "--enabled", "--weekday", "--hour", "--minute"}),
        frozenset({"--generate", "--wait"}),
    ),
}

_READONLY_DUAL_MOMO_CLI_SPECS: dict[str, tuple[frozenset[str], frozenset[str]]] = {
    "life-illustrations": (frozenset({"--after", "--limit"}), frozenset()),
    "briefing": (frozenset(), frozenset()),
    "dream": (frozenset(), frozenset()),
    "pulse-config": (frozenset(), frozenset()),
    "weekly-wrapped": (frozenset(), frozenset()),
}

_NOTEBOOK_RO_FLAGS = (frozenset({"--path", "--category", "--slug"}), frozenset())
_NOTEBOOK_RW_FLAGS = (
    frozenset({"--path", "--to-path", "--category", "--slug", "--title", "--content", "--mode"}),
    frozenset({"--overwrite"}),
)
_NOTEBOOK_WRITE_ACTIONS = frozenset({"write", "remove", "move"})

_TODOS_RO_FLAGS = (frozenset({"--day", "--category"}), frozenset({"--open-only", "--include-dismissed"}))
_TODOS_RW_FLAGS = (
    frozenset({"--day", "--todo-id", "--category", "--title", "--detail", "--due", "--source", "--status", "--completed", "--completion-hint"}),
    frozenset({"--open-only", "--include-dismissed", "--reopen", "--wait"}),
)
_TODOS_WRITE_ACTIONS = frozenset({"add", "update", "complete", "dismiss", "renew", "refresh"})

_CONNECTORS_RO_FLAGS = (
    frozenset({"--action", "--connector", "--item-id", "--limit", "--url", "--chat-id", "--query"}),
    frozenset({"--items", "--include-bots"}),
)
_CONNECTORS_RW_FLAGS = (
    frozenset({
        "--action",
        "--connector",
        "--item-id",
        "--limit",
        "--sync-days",
        "--app-id",
        "--app-secret",
        "--domain",
        "--url",
        "--chat-id",
        "--query",
        "--target",
        "--rule-json",
        "--rule-id",
    }),
    frozenset({"--items", "--include-bots", "--open"}),
)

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

_PERMITTED_WRITE_CONNECTOR_ACTIONS = _READONLY_CONNECTOR_ACTIONS | frozenset({
    "sync",
    "start-feishu-oauth",
    "mute",
    "unmute",
    "policy-upsert",
    "policy-delete",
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

_RM_DESTRUCTIVE_RE = re.compile(
    r"\brm\s+(?:--?[a-zA-Z][a-zA-Z-]*\s+)*(?:-[a-zA-Z]*[rR][a-zA-Z]*\b|--recursive\b)",
)

_LARK_CLI_WRITE_VERBS = frozenset({
    "add",
    "approve",
    "cancel",
    "close",
    "copy",
    "create",
    "delete",
    "edit",
    "forward",
    "import",
    "invite",
    "kick",
    "logout",
    "move",
    "patch",
    "pin",
    "post",
    "publish",
    "put",
    "reject",
    "remove",
    "reply",
    "revoke",
    "send",
    "set",
    "submit",
    "unpin",
    "update",
    "upload",
    "write",
})
_LARK_GLOBAL_VALUE_FLAGS = frozenset({
    "--as",
    "--format",
    "--profile",
    "--config",
    "--domain",
    "--tenant",
    "--user",
    "--output",
    "--timeout",
    "--env",
    "--identity",
    "--app",
    "-f",
    "-p",
    "-c",
    "-o",
})
_LARK_GLOBAL_BOOL_FLAGS = frozenset({"-v", "--verbose", "--debug", "--json", "--quiet", "-q"})
_API_MUTATING_FLAGS_RE = re.compile(
    r"(?:(?:-X|--method)(?:=|\s+)(?:POST|PUT|PATCH|DELETE)\b|(?:^|\s)(?:--data|-d|--input)(?:=|\s|$))",
    re.IGNORECASE,
)

_GH_WRITE_SUBCMDS = re.compile(
    r"\bgh\s+(?:"
    r"(?:pr|issue|release|repo)\s+(?:create|merge|close|edit|comment|delete|archive|review)\b"
    r"|api\b[^\n;|&]*(?:(?:-X|--method)(?:=|\s+)(?:POST|PUT|PATCH|DELETE)\b|(?:^|\s)(?:-f|-F|--field|--raw-field|--input)(?:=|\s|$))"
    r")",
    re.IGNORECASE,
)
_MOMO_CLI_DISCONNECT_RE = re.compile(r"\bmomo-cli\b[^\n;|&]*--action(?:=|\s+)disconnect\b", re.IGNORECASE)
_SHELL_SEGMENT_SPLIT_RE = re.compile(r"(?:&&|\|\||[;|\n\r])")


def _is_mutating_external_cli(cmd: str) -> bool:
    """Detect explicitly mutating external CLI invocations (e.g. `lark-cli` write subcommands and `gh` writes)."""
    if not cmd:
        return False
    if _GH_WRITE_SUBCMDS.search(cmd) or _MOMO_CLI_DISCONNECT_RE.search(cmd):
        return True
    for segment in _split_shell_segments(cmd):
        seg = segment.strip()
        if not seg or "lark-cli" not in seg.lower():
            continue
        try:
            tokens = shlex.split(seg)
        except ValueError:
            tokens = seg.split()
        for idx, tok in enumerate(tokens):
            if Path(tok).name.lower() != "lark-cli":
                continue
            sub_tokens: list[str] = []
            j = idx + 1
            while j < len(tokens) and len(sub_tokens) < 4:
                nxt = tokens[j]
                if nxt == "--":
                    break
                if nxt.startswith("-"):
                    flag = nxt.split("=", 1)[0].lower()
                    if flag in _LARK_GLOBAL_VALUE_FLAGS:
                        j += 1 if "=" in nxt else 2
                        continue
                    if flag in _LARK_GLOBAL_BOOL_FLAGS or not sub_tokens:
                        j += 1
                        continue
                    break
                sub_tokens.append(nxt.lower())
                j += 1
                if nxt.startswith("+"):
                    break
            for sub in sub_tokens:
                parts = [p for p in re.split(r"[^a-z0-9]+", sub.lstrip("+")) if p]
                if any(p in _LARK_CLI_WRITE_VERBS for p in parts):
                    return True
            if "api" in sub_tokens and _API_MUTATING_FLAGS_RE.search(seg):
                return True
    return False

_SAFE_CACHE_READ_SHELL_CMDS = frozenset({"cat", "head", "tail", "wc", "file", "stat"})
_SINGLE_FILE_READ_TOOL_NAMES = frozenset({
    "read_file",
    "view_file",
    "view_file_outline",
    "view_code_item",
    "read_many_files",
})
_RECURSIVE_SEARCH_TOOL_NAMES = frozenset({"grep_search", "find_by_name", "search_files", "glob"})

# Strictly non-interpreter, non-output-writing local inspection utilities.
# Note: `uniq` is intentionally excluded because `uniq [input [output]]` writes to its 2nd positional arg.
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

_SAFE_GIT_BRANCH_READONLY_FLAGS = frozenset({
    "-a",
    "--all",
    "-r",
    "--remotes",
    "-v",
    "-vv",
    "--verbose",
    "--list",
    "--show-current",
    "--no-color",
})

_SAFE_WORKTREE_CMDS = _SAFE_LOCAL_READ_CMDS | _SAFE_WORKTREE_MUTATING_CMDS | frozenset({"git"})


def _extract_allowlisted_base_cmd(exe: str) -> str | None:
    """Return the allowlisted base command ONLY for bare names or exact `/bin/<cmd>` / `/usr/bin/<cmd>`."""
    if not exe:
        return None
    if "/" not in exe:
        cand = exe.lower()
        return cand if cand in _SAFE_WORKTREE_CMDS else None
    for prefix in ("/bin/", "/usr/bin/"):
        if exe.startswith(prefix):
            rest = exe[len(prefix) :]
            if rest and "/" not in rest and rest not in (".", ".."):
                cand = rest.lower()
                return cand if cand in _SAFE_WORKTREE_CMDS else None
    return None


def _parse_momo_cli_options(
    tokens: Sequence[str],
    *,
    value_flags: Collection[str] = (),
    bool_flags: Collection[str] = (),
) -> tuple[bool, list[str], dict[str, list[str]]]:
    """Validate EVERY `-*` option token against exact full-name allowlists and separate true positionals.

    Returns `(ok, positionals, flag_values)`:
    - Rejects any unknown or abbreviated option token (closing Python `argparse` prefix-abbreviation bypasses).
    - Rejects missing flag values (e.g. trailing `--action`).
    - Never mistakes an option value (e.g. `--args-json list_calendars`) for a positional argument.
    """
    vset = set(value_flags)
    bset = set(bool_flags)
    positionals: list[str] = []
    flag_values: dict[str, list[str]] = {}
    idx = 0
    n = len(tokens)
    end_of_opts = False
    while idx < n:
        tok = tokens[idx]
        if end_of_opts:
            positionals.append(tok)
            idx += 1
            continue
        if tok == "--":
            end_of_opts = True
            idx += 1
            continue
        if tok.startswith("-"):
            if "=" in tok:
                flag, val = tok.split("=", 1)
                if flag in vset:
                    flag_values.setdefault(flag, []).append(val)
                    idx += 1
                    continue
                return False, [], {}
            if tok in bset:
                flag_values.setdefault(tok, []).append("1")
                idx += 1
                continue
            if tok in vset:
                if idx + 1 >= n:
                    return False, [], {}
                flag_values.setdefault(tok, []).append(tokens[idx + 1])
                idx += 2
                continue
            return False, [], {}
        positionals.append(tok)
        idx += 1
    return True, positionals, flag_values


def _parse_momo_cli_command(cmd: str, momo_cli_path: Path | None) -> tuple[bool, str, list[str]]:
    """Return `(is_momo_cli, subcommand, rest_tokens)` if cmd safely invokes MoMo's CLI."""
    ok, tokens, leading_var = _tokenize_single_shell_command(cmd)
    if not ok or len(tokens) < 2:
        return False, "", []
    exe = tokens[0]
    is_cli = leading_var or exe == "momo-cli"
    if not is_cli and momo_cli_path is not None:
        with contextlib.suppress(OSError):
            expanded_exe = os.path.expanduser(exe)
            if os.path.isabs(expanded_exe) and os.path.realpath(expanded_exe) == os.path.realpath(str(momo_cli_path)):
                is_cli = True
    if not is_cli:
        return False, "", []
    return True, tokens[1].lower(), tokens[2:]


def _is_readonly_momo_cli(cmd: str, momo_cli_path: Path | None) -> bool:
    is_cli, subcmd, rest = _parse_momo_cli_command(cmd, momo_cli_path)
    if not is_cli:
        return False
    if subcmd in _READONLY_MOMO_CLI_SPECS:
        vflags, bflags = _READONLY_MOMO_CLI_SPECS[subcmd]
        ok, _, _ = _parse_momo_cli_options(rest, value_flags=vflags, bool_flags=bflags)
        return ok
    if subcmd in _READONLY_DUAL_MOMO_CLI_SPECS:
        vflags, bflags = _READONLY_DUAL_MOMO_CLI_SPECS[subcmd]
        ok, positionals, _ = _parse_momo_cli_options(rest, value_flags=vflags, bool_flags=bflags)
        return ok and not positionals
    if subcmd == "notebook":
        vflags, bflags = _NOTEBOOK_RO_FLAGS
        ok, positionals, _ = _parse_momo_cli_options(rest, value_flags=vflags, bool_flags=bflags)
        return ok and len(positionals) == 1 and positionals[0].lower() in ("list", "read")
    if subcmd == "today-todos":
        vflags, bflags = _TODOS_RO_FLAGS
        ok, positionals, _ = _parse_momo_cli_options(rest, value_flags=vflags, bool_flags=bflags)
        return ok and (not positionals or (len(positionals) == 1 and positionals[0].lower() == "list"))
    if subcmd == "connectors":
        vflags, bflags = _CONNECTORS_RO_FLAGS
        ok, positionals, fvals = _parse_momo_cli_options(rest, value_flags=vflags, bool_flags=bflags)
        if not ok or positionals:
            return False
        actions = fvals.get("--action", [])
        if len(actions) > 1:
            return False
        action = (actions[0] if actions else "").strip().lower()
        return action in _READONLY_CONNECTOR_ACTIONS
    if subcmd == "pim":
        ok, positionals, _ = _parse_momo_cli_options(rest, value_flags=("--args-json",))
        return ok and len(positionals) == 1 and positionals[0].strip().lower() in _READONLY_PIM_OPS
    return False


def _is_permitted_momo_cli_write(cmd: str, momo_cli_path: Path | None) -> tuple[bool, str]:
    is_cli, subcmd, rest = _parse_momo_cli_command(cmd, momo_cli_path)
    if not is_cli:
        return False, ""
    if subcmd in _WRITE_MOMO_CLI_SPECS:
        vflags, bflags = _WRITE_MOMO_CLI_SPECS[subcmd]
        ok, _, _ = _parse_momo_cli_options(rest, value_flags=vflags, bool_flags=bflags)
        return (True, subcmd) if ok else (False, "")
    if subcmd == "notebook":
        vflags, bflags = _NOTEBOOK_RW_FLAGS
        ok, positionals, _ = _parse_momo_cli_options(rest, value_flags=vflags, bool_flags=bflags)
        if ok and len(positionals) == 1 and positionals[0].lower() in _NOTEBOOK_WRITE_ACTIONS:
            return True, subcmd
        return False, ""
    if subcmd == "today-todos":
        vflags, bflags = _TODOS_RW_FLAGS
        ok, positionals, _ = _parse_momo_cli_options(rest, value_flags=vflags, bool_flags=bflags)
        if ok and len(positionals) == 1 and positionals[0].lower() in _TODOS_WRITE_ACTIONS:
            return True, subcmd
        return False, ""
    if subcmd == "connectors":
        vflags, bflags = _CONNECTORS_RW_FLAGS
        ok, positionals, fvals = _parse_momo_cli_options(rest, value_flags=vflags, bool_flags=bflags)
        if not ok or positionals:
            return False, ""
        actions = fvals.get("--action", [])
        if len(actions) > 1:
            return False, "disconnect"
        action = (actions[0] if actions else "").strip().lower()
        if action == "disconnect":
            return False, "disconnect"
        if action not in _PERMITTED_WRITE_CONNECTOR_ACTIONS:
            return False, ""
        return True, subcmd
    if subcmd == "pim":
        ok, positionals, _ = _parse_momo_cli_options(rest, value_flags=("--args-json",))
        if ok and len(positionals) == 1 and positionals[0].strip():
            return True, subcmd
        return False, ""
    return False, ""


# Per-command allowlist of safe, no-argument, non-symlink-following boolean short flags.
# Any combined short cluster (`-xy...`, len > 2) containing a character outside its command's set
# (such as path-taking `-f`, `-X`, `-O`, `-r`, `-t`, `-m`, `-C` or attached values like `-of<path>`)
# is rejected so the caller must pass separated flags (`-o -f <path>`) whose path token is validated normally.
_SAFE_BOOLEAN_SHORT_FLAGS: dict[str, frozenset[str]] = {
    "ls": frozenset({"a", "A", "l", "h", "1", "r", "t", "S", "d", "F", "G", "R", "i", "n", "s", "p", "m", "U", "u", "c", "P"}),
    "cat": frozenset({"n", "b", "s", "e", "t", "v", "u", "E", "T", "A"}),
    "head": frozenset({"q", "v"}),
    "tail": frozenset({"q", "v", "r"}),
    "wc": frozenset({"l", "w", "c", "m", "L"}),
    "pwd": frozenset({"L", "P"}),
    "grep": frozenset({"i", "n", "H", "h", "l", "L", "c", "v", "w", "x", "F", "E", "P", "o", "q", "s", "a", "I", "r", "b", "u", "Z", "z", "p"}),
    "rg": frozenset({"i", "s", "S", "n", "N", "H", "I", "l", "c", "v", "w", "x", "F", "a", "u", "q", "o", "P", "U", "0", "b", "p", "z", "h", "V"}),
    "diff": frozenset({"u", "c", "q", "N", "s", "i", "E", "Z", "b", "w", "B", "a", "t", "T", "d", "n", "y", "p", "l"}),
    "stat": frozenset({"x", "s", "r", "q", "n"}),
    "file": frozenset({"b", "i", "I", "k", "n", "p", "r", "s", "z", "Z", "0", "h"}),
    "cp": frozenset({"p", "f", "i", "n", "v", "P"}),
    "mv": frozenset({"f", "i", "n", "v", "u"}),
    "mkdir": frozenset({"p", "v"}),
    "touch": frozenset({"a", "c", "m", "h"}),
    "echo": frozenset({"n", "e", "E"}),
    "printf": frozenset(),
    "git": frozenset({"a", "r", "v", "s", "b", "w", "q", "i", "u", "M"}),
}

# Explicit symlink-following or recursive-dereferencing flags that could traverse symlinks
# pointing outside the isolated worktree (covering both macOS BSD and GNU tool semantics).
_FORBIDDEN_SYMLINK_FLAGS: dict[str, frozenset[str]] = {
    "rg": frozenset({"-L", "--follow"}),
    "grep": frozenset({"-R", "-S", "-O", "--dereference-recursive"}),
    "ls": frozenset({"-L", "-H", "--dereference", "--dereference-command-line", "--dereference-command-line-symlink-to-dir"}),
    "cp": frozenset({"-r", "-R", "-a", "-L", "-H", "--recursive", "--archive", "--dereference", "--copy-contents"}),
    "diff": frozenset({"-r", "--recursive", "-S", "--starting-file"}),
    "stat": frozenset({"-L", "--dereference"}),
    "file": frozenset({"-L", "--dereference"}),
    "wc": frozenset({"--files0-from"}),
}

# Separated single-char path-taking flags whose immediately following token MUST be path-validated
# (even if that following token starts with `-`).
_SINGLE_CHAR_PATH_FLAGS: dict[str, frozenset[str]] = {
    "grep": frozenset({"f"}),
    "rg": frozenset({"f"}),
    "diff": frozenset({"X"}),
    "git": frozenset({"C", "O"}),
    "touch": frozenset({"r"}),
    "cp": frozenset({"t"}),
    "mv": frozenset({"t"}),
    "file": frozenset({"f", "m"}),
}

# Separated single-char non-path value flags permitted as standalone 2-char options (`-n 20`, `-e pat`, etc.).
_SAFE_VALUE_SHORT_FLAGS: dict[str, frozenset[str]] = {
    "head": frozenset({"n", "c"}),
    "tail": frozenset({"n", "c"}),
    "grep": frozenset({"e", "m", "A", "B", "C"}),
    "rg": frozenset({"e", "g", "t", "T", "m", "A", "B", "C", "M"}),
    "diff": frozenset({"U", "C", "I", "F", "L", "x", "D"}),
    "stat": frozenset({"f", "t"}),
    "mkdir": frozenset({"m"}),
    "touch": frozenset({"t", "d"}),
    "git": frozenset({"n", "U", "S", "G"}),
}


def _validate_safe_command_options(base_cmd: str, tokens: Sequence[str]) -> tuple[bool, str]:
    """Reject symlink-following flags, unallowlisted standalone short flags, and non-boolean short clusters."""
    safe_bools = _SAFE_BOOLEAN_SHORT_FLAGS.get(base_cmd, frozenset())
    safe_values = _SAFE_VALUE_SHORT_FLAGS.get(base_cmd, frozenset())
    path_flags = _SINGLE_CHAR_PATH_FLAGS.get(base_cmd, frozenset())
    allowed_standalone = safe_bools | safe_values | path_flags
    forbidden_sym = _FORBIDDEN_SYMLINK_FLAGS.get(base_cmd, frozenset())
    end_of_opts = False
    for tok in tokens[1:]:
        if end_of_opts:
            continue
        if tok == "--":
            end_of_opts = True
            continue
        if not tok.startswith("-") or tok == "-":
            continue
        flag_name = tok.split("=", 1)[0] if tok.startswith("--") else tok
        if flag_name in forbidden_sym:
            return False, f"Symlink-following or recursive flag '{tok}' on '{base_cmd}' requires confirmation."
        if not tok.startswith("--"):
            if len(tok) == 2:
                ch = tok[1]
                if base_cmd in ("head", "tail", "git") and ch.isdigit():
                    continue
                if ch not in allowed_standalone:
                    return (
                        False,
                        f"Short option '{tok}' on '{base_cmd}' is not allowlisted; confirm before running.",
                    )
            else:
                if base_cmd in ("head", "tail", "git") and tok[1:].isdigit():
                    continue
                if base_cmd in ("head", "tail") and tok[1] in ("n", "c") and tok[2:].isdigit():
                    continue
                if base_cmd == "git" and tok[1] == "n" and tok[2:].isdigit():
                    continue
                if not all(ch in safe_bools for ch in tok[1:]):
                    return (
                        False,
                        f"Combined or attached short option '{tok}' on '{base_cmd}' is not allowlisted; pass separate flags or confirm.",
                    )
    return True, ""


def _extract_candidate_arg_paths(tokens: Sequence[str], *, base_cmd: str = "") -> list[str]:
    """Extract every path-like value from command arguments (`--opt=/path`, separated `-f <path>`, and positionals)."""
    path_flags = _SINGLE_CHAR_PATH_FLAGS.get(base_cmd, frozenset())
    found: list[str] = []
    end_of_opts = False
    idx = 0
    n = len(tokens)
    while idx < n:
        tok = tokens[idx]
        if end_of_opts:
            found.append(tok)
            idx += 1
            continue
        if tok == "--":
            end_of_opts = True
            idx += 1
            continue
        if tok.startswith("-") and "=" in tok:
            _, val = tok.split("=", 1)
            if val:
                found.append(val)
            idx += 1
            continue
        if tok.startswith("-") and not tok.startswith("--") and len(tok) == 2 and tok[1] in path_flags:
            if idx + 1 < n:
                found.append(tokens[idx + 1])
                idx += 2
            else:
                idx += 1
            continue
        if not tok.startswith("-"):
            found.append(tok)
        idx += 1
    return found


_FORBIDDEN_GIT_FLAGS = frozenset({
    "-c",
    "-p",
    "--output",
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
    "--output=",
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
) -> tuple[bool, str, Path]:
    """Allow strictly read-only git inspection without unknown global flags, `--output`, pagers, or branch creation."""
    for tok in tokens[1:]:
        if tok in _FORBIDDEN_GIT_FLAGS or tok.startswith(_FORBIDDEN_GIT_PREFIXES):
            return False, f"Git config/output/exec flag '{tok}' requires confirmation.", base_cwd
        if tok.startswith("-c") and len(tok) > 2 and not tok.startswith("--"):
            return False, f"Git config flag '{tok}' requires confirmation.", base_cwd
    idx = 1
    effective_cwd = base_cwd
    allowed_roots = (worktree_root, *allowed_read_roots)
    while idx < len(tokens):
        tok = tokens[idx]
        if tok == "-C":
            if idx + 1 >= len(tokens):
                return False, "Incomplete git -C option.", effective_cwd
            target = tokens[idx + 1]
            if _is_sensitive_path(target, base_cwd=effective_cwd):
                return False, f"Git targets sensitive path: {Path(target).name}", effective_cwd
            if not any(_path_is_within(target, r, base_cwd=effective_cwd) for r in allowed_roots):
                return False, f"Git -C targets path outside allowed workspace: {target}", effective_cwd
            cand = Path(_normalize_candidate_path(target)).expanduser()
            effective_cwd = cand if cand.is_absolute() else (effective_cwd / cand)
            idx += 2
            continue
        if tok.startswith("-"):
            # Reject ALL other leading global flags (e.g. `--namespace`, `-p`, `--paginate`, `--git-dir`).
            return False, f"Git global flag '{tok}' requires confirmation.", effective_cwd
        subcmd = tok.lower()
        if subcmd not in _SAFE_READONLY_GIT_SUBCMDS:
            return False, f"Git subcommand '{subcmd}' requires explicit confirmation.", effective_cwd
        if subcmd == "branch":
            for arg in tokens[idx + 1 :]:
                if arg in _SAFE_GIT_BRANCH_READONLY_FLAGS or arg.startswith("--color="):
                    continue
                return False, f"Mutating or positional git branch argument '{arg}' requires explicit confirmation.", effective_cwd
        return True, "", effective_cwd
    return False, "Empty git invocation denied.", effective_cwd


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


_IMAGE_GEN_FORBIDDEN_KEYS = frozenset({
    "CommandLine",
    "command_line",
    "command",
    "cmd",
    "Path",
    "path",
    "TargetFile",
    "target_file",
    "FilePath",
    "file_path",
    "AbsolutePath",
    "ServerName",
    "server_name",
    "ToolName",
    "tool_name",
})


class ImageGeneratorOnlyPolicy:
    """Fail-closed policy allowing ONLY `invoke_subagent` with `TypeName == 'image-generator'` via `allow_once`.

    Denies ALL shell commands, file reads/writes/edits, MCP tools, web search, workflows, swarms,
    `define_subagent`, and any other subagent `TypeName` (`self`, `research`, etc.), always with
    `escalation=None` and NEVER selecting `allow_always`.
    """

    def evaluate(
        self,
        tool_call: dict[str, Any],
        options: list[dict[str, Any]],
    ) -> PermissionDecision:
        name = str(tool_call.get("name") or "").strip().lower()
        kind = str(tool_call.get("kind") or "").strip().lower()
        if name != "invoke_subagent" or kind in {"execute", "edit", "write", "delete", "mcp"}:
            return PermissionDecision(
                allow=False,
                reason=f"Image-generator-only policy denied tool '{name or kind or 'tool'}'.",
                option_id=_pick_option_id(options, allow=False),
                escalation=None,
            )

        raw_input = tool_call.get("rawInput") if isinstance(tool_call.get("rawInput"), dict) else {}
        args = tool_call.get("args") if isinstance(tool_call.get("args"), dict) else {}

        for mapping in (raw_input, args):
            if any(k in mapping for k in _IMAGE_GEN_FORBIDDEN_KEYS):
                return PermissionDecision(
                    allow=False,
                    reason="Image-generator-only policy rejected unexpected keys in invoke_subagent.",
                    option_id=_pick_option_id(options, allow=False),
                    escalation=None,
                )

        type_values: list[str] = []
        for mapping in (raw_input, args):
            for key in ("TypeName", "type_name"):
                if key in mapping:
                    val = mapping.get(key)
                    if not isinstance(val, str):
                        return PermissionDecision(
                            allow=False,
                            reason="Image-generator-only policy rejected non-string TypeName.",
                            option_id=_pick_option_id(options, allow=False),
                            escalation=None,
                        )
                    type_values.append(val.strip())

        if not type_values or any(v != "image-generator" for v in type_values):
            reported = type_values[0] if type_values else ""
            return PermissionDecision(
                allow=False,
                reason=f"Image-generator-only policy rejected invoke_subagent TypeName '{reported}'.",
                option_id=_pick_option_id(options, allow=False),
                escalation=None,
            )

        for mapping in (raw_input, args):
            for key in ("Workspace", "workspace"):
                if key in mapping and mapping.get(key) is not None:
                    ws = str(mapping.get(key) or "").strip().lower()
                    if ws and ws != "inherit":
                        return PermissionDecision(
                            allow=False,
                            reason=f"Image-generator-only policy rejected Workspace '{ws}'.",
                            option_id=_pick_option_id(options, allow=False),
                            escalation=None,
                        )

        opt_id = _pick_option_id(options, allow=True)
        if options and opt_id is None:
            return PermissionDecision(
                allow=False,
                reason="Image-generator-only policy found no non-persistent allow_once option.",
                option_id=_pick_option_id(options, allow=False),
                escalation=None,
            )
        return PermissionDecision(
            allow=True,
            reason="Built-in image-generator subagent permitted once.",
            option_id=opt_id,
            escalation=None,
        )


class ReadOnlyPolicy:
    """Strict read-only policy for ambient triage.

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
        self.allowed_read_roots = tuple(_anchor_dir(r) for r in allowed_read_roots)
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

        is_workflow = _is_workflow_tool_call(tool_call)
        if is_workflow:
            return PermissionDecision(
                allow=False,
                reason="Read-only policy rejected workflow execution tool.",
                option_id=_pick_option_id(options, allow=False),
            )

        if kind in {"edit", "delete", "write"} or name in (_MUTATING_TOOL_NAMES - _SHELL_TOOL_NAMES):
            return PermissionDecision(
                allow=False,
                reason=f"Read-only policy rejected mutating tool '{name or kind}'.",
                option_id=_pick_option_id(options, allow=False),
            )

        if _is_shell_tool_call(tool_call, mcp=mcp, is_workflow=is_workflow):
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
            if not self.allowed_read_roots:
                return PermissionDecision(
                    allow=False,
                    reason=f"Read-only policy denied tool '{title}' with empty allowed_read_roots.",
                    option_id=_pick_option_id(options, allow=False),
                )
            tool_cwd, base_cwd = _resolve_tool_cwd(tool_call, self.allowed_read_roots[0])
            if tool_cwd is not None and _is_sensitive_path(str(tool_cwd)):
                return PermissionDecision(
                    allow=False,
                    reason=f"Read-only policy blocked access in sensitive directory: {tool_cwd.name}",
                    option_id=_pick_option_id(options, allow=False),
                )
            for p in paths:
                if _is_sensitive_path(p, base_cwd=base_cwd):
                    return PermissionDecision(
                        allow=False,
                        reason=f"Read-only policy blocked access to sensitive path: {Path(p).name}",
                        option_id=_pick_option_id(options, allow=False),
                    )
                if not any(_path_is_within(p, root, base_cwd=base_cwd) for root in self.allowed_read_roots):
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


DEFAULT_AGY_CHAT_PERMISSION_MODE = "codex_parity"
AGY_CHAT_PERMISSION_MODES: frozenset[str] = frozenset({
    "codex_parity",
    "confirm_destructive",
    "strict",
})


def _hash_workflow_script_file(path_str: str, *, base_cwd: Path) -> tuple[bool, str]:
    """Return `(ok, sha256_prefix_or_sentinel)` for a `run_workflow` `ScriptPath` file."""
    norm = _normalize_candidate_path(path_str)
    if not norm or "\x00" in norm:
        return False, ""
    try:
        cand = Path(norm).expanduser()
        if not cand.is_absolute():
            cand = base_cwd / cand
        resolved = Path(os.path.realpath(str(cand)))
    except (OSError, ValueError):
        return False, ""
    if _is_sensitive_path(str(resolved)):
        return False, ""
    try:
        st = os.stat(str(resolved))
    except FileNotFoundError:
        return True, "missing"
    except OSError:
        return False, ""
    if not stat.S_ISREG(st.st_mode) or st.st_size > _MAX_WORKFLOW_SCRIPT_BYTES:
        return False, ""
    try:
        data = resolved.read_bytes()
    except OSError:
        return False, ""
    return True, hashlib.sha256(data).hexdigest()[:12]


def normalize_chat_permission_mode(raw: Any) -> tuple[str, bool]:
    """Return `(canonical_mode, was_valid)`: default to `codex_parity` when unset/empty, fail closed to `strict` on invalid values."""
    if raw is None:
        return DEFAULT_AGY_CHAT_PERMISSION_MODE, True
    if not isinstance(raw, str):
        return "strict", False
    cleaned = raw.strip().lower()
    if not cleaned:
        return DEFAULT_AGY_CHAT_PERMISSION_MODE, True
    if cleaned in AGY_CHAT_PERMISSION_MODES:
        return cleaned, True
    return "strict", False


class _GrantAwarePolicyMixin:
    """Shared single-use confirmation grant, best-effort sensitive guardrail & non-persistent `allow_once` helpers."""

    worktree_root: Path
    data_dir: Path | None
    _agy_home_dir: Path | None
    grant_store: OneTimeGrantStore | None
    scope_id: str

    def _allow_once(self, options: list[dict[str, Any]], reason: str) -> PermissionDecision:
        opt_id = _pick_option_id(options, allow=True)
        if options and opt_id is None:
            return PermissionDecision(
                allow=False,
                reason="Permission policy found no non-persistent allow_once option.",
                option_id=_pick_option_id(options, allow=False),
                escalation=None,
            )
        return PermissionDecision(
            allow=True,
            reason=reason,
            option_id=opt_id,
            escalation=None,
        )

    def _hard_deny(self, options: list[dict[str, Any]], reason: str) -> PermissionDecision:
        return PermissionDecision(
            allow=False,
            reason=reason,
            option_id=_pick_option_id(options, allow=False),
            escalation=None,
        )

    def _has_grant(self, target: str) -> bool:
        if not self.grant_store or not self.scope_id or not target:
            return False
        if _command_touches_sensitive_path(
            target,
            base_cwd=self.worktree_root,
            data_dir=self.data_dir,
            home_dir=self._agy_home_dir,
        ):
            return False
        return self.grant_store.has_grant(self.scope_id, target)

    def _try_consume_grant(self, target: str, options: list[dict[str, Any]]) -> PermissionDecision | None:
        if not self.grant_store or not self.scope_id or not target:
            return None
        if _command_touches_sensitive_path(
            target,
            base_cwd=self.worktree_root,
            data_dir=self.data_dir,
            home_dir=self._agy_home_dir,
        ):
            return None
        opt_id = _pick_option_id(options, allow=True)
        if options and opt_id is None:
            return self._hard_deny(options, "Permission policy found no non-persistent allow_once option.")
        if self.grant_store.consume(self.scope_id, target):
            return PermissionDecision(
                allow=True,
                reason="Permitted by single-use user confirmation grant.",
                option_id=opt_id,
            )
        return None

    def _try_consume_all_grants(self, targets: Sequence[str], options: list[dict[str, Any]]) -> PermissionDecision | None:
        if not self.grant_store or not self.scope_id or not targets:
            return None
        if any(
            _command_touches_sensitive_path(
                t,
                base_cwd=self.worktree_root,
                data_dir=self.data_dir,
                home_dir=self._agy_home_dir,
            )
            for t in targets
        ):
            return None
        opt_id = _pick_option_id(options, allow=True)
        if options and opt_id is None:
            return self._hard_deny(options, "Permission policy found no non-persistent allow_once option.")
        if self.grant_store.consume_all(self.scope_id, targets):
            return PermissionDecision(
                allow=True,
                reason="Permitted by single-use user confirmation grant.",
                option_id=opt_id,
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
        if not record_grant_pending:
            return self._hard_deny(options, reason)
        name = str(tool_call.get("name") or "").strip() or "tool"
        kind = str(tool_call.get("kind") or "").strip() or "unknown"
        title = str(tool_call.get("title") or name).strip()[:120]
        target = _normalize_grant_target(command_or_path)[:1024]
        grant_id = ""
        if self.grant_store and self.scope_id and (target or title):
            grant_id = self.grant_store.record_pending(self.scope_id, target or title)
        esc = EscalationRecord(
            tool_name=name,
            kind=kind,
            title=title,
            reason=reason,
            command_or_path=target,
            grant_id=grant_id,
        )
        return PermissionDecision(
            allow=False,
            reason=reason,
            option_id=_pick_option_id(options, allow=False),
            escalation=esc,
        )

    def _evaluate_sensitive_hard_floor(
        self,
        tool_call: dict[str, Any],
        options: list[dict[str, Any]],
        *,
        tool_cwd: Path | None,
        base_cwd: Path,
        paths: Sequence[str],
        mcp: tuple[str, str, dict[str, Any]] | None,
        is_file_mutation: bool,
        is_shell: bool,
        inline_scripts: Sequence[str],
    ) -> tuple[PermissionDecision | None, str]:
        """Best-effort client-side sensitive-credential guardrail shared across chat & worker policies.

        Note: Once arbitrary shell/interpreters are permitted (e.g. `codex_parity`), static client-side
        inspection cannot exhaustively defeat dynamic variable or interpreter string concatenation;
        OS-level isolation relies on `--sandbox` and host file permissions.
        """
        name = str(tool_call.get("name") or "").strip().lower()
        kind = str(tool_call.get("kind") or "").strip().lower()
        is_recursive_search_tool = mcp is None and (name in _RECURSIVE_SEARCH_TOOL_NAMES or kind == "search")
        is_dir_list_tool = mcp is None and (name in {"list_dir", "ls"} or kind == "list")

        if tool_cwd is not None and _is_sensitive_path(str(tool_cwd)):
            return self._hard_deny(options, f"Blocked tool running in sensitive directory: {tool_cwd.name}"), ""

        for p in paths:
            if _is_sensitive_path(p, base_cwd=base_cwd):
                return self._hard_deny(options, f"Blocked access to sensitive path: {Path(p).name}"), ""
            if is_file_mutation and _is_write_protected_path(p, base_cwd=base_cwd):
                return self._hard_deny(options, f"Blocked write to protected/sensitive file: {Path(p).name}"), ""
            if any(ch in p for ch in _GLOB_META_CHARS) and _wildcard_token_touches_sensitive(
                p,
                base_cwd=base_cwd,
                data_dir=self.data_dir,
                home_dir=self._agy_home_dir,
            ):
                return self._hard_deny(options, f"Blocked wildcard access to sensitive path: {Path(p).name}"), ""
            if (is_dir_list_tool or is_recursive_search_tool) and _is_credential_container_dir(
                p,
                base_cwd=base_cwd,
                data_dir=self.data_dir,
                home_dir=self._agy_home_dir,
            ):
                return self._hard_deny(options, f"Blocked directory inspection on credential container: {Path(p).name}"), ""
            if is_recursive_search_tool and _is_broad_credential_ancestor_dir(
                p,
                base_cwd=base_cwd,
                data_dir=self.data_dir,
                home_dir=self._agy_home_dir,
            ):
                return self._hard_deny(options, "Blocked recursive search on broad credential ancestor directory."), ""

        if (is_dir_list_tool or is_recursive_search_tool) and not paths and tool_cwd is not None:
            if _is_credential_container_dir(
                str(tool_cwd),
                data_dir=self.data_dir,
                home_dir=self._agy_home_dir,
            ):
                return self._hard_deny(options, f"Blocked directory inspection on credential container: {tool_cwd.name}"), ""
            if is_recursive_search_tool and _is_broad_credential_ancestor_dir(
                str(tool_cwd),
                data_dir=self.data_dir,
                home_dir=self._agy_home_dir,
            ):
                return self._hard_deny(options, "Blocked recursive search on broad credential ancestor directory."), ""

        if mcp is not None:
            server, tool, call_args = mcp
            if server == "momo" and tool == "momo_read_daily_evidence":
                return (
                    self._hard_deny(
                        options,
                        "MCP tool 'momo/momo_read_daily_evidence' is restricted to active Dream review sessions.",
                    ),
                    "",
                )
            if server == "momo":
                for nb_key in ("path", "from_path", "to_path"):
                    nb_val = call_args.get(nb_key)
                    if isinstance(nb_val, str) and nb_val.strip() and _is_sensitive_path(nb_val, base_cwd=base_cwd):
                        return self._hard_deny(options, f"Blocked sensitive notebook path: {Path(nb_val).name}"), ""
            else:
                for p in _extract_paths_from_mapping(call_args):
                    if _is_sensitive_path(p, base_cwd=base_cwd):
                        return self._hard_deny(options, f"Blocked MCP access to sensitive path: {Path(p).name}"), ""

        for script in inline_scripts:
            if _command_touches_sensitive_path(
                script,
                base_cwd=base_cwd,
                data_dir=self.data_dir,
                home_dir=self._agy_home_dir,
            ):
                return (
                    self._hard_deny(
                        options,
                        "Blocked inline workflow script referencing protected/sensitive path or credential command.",
                    ),
                    "",
                )

        for script_path in _extract_workflow_script_paths(tool_call):
            resolved_script = _resolve_real_path(script_path, base_cwd=base_cwd)
            if resolved_script is not None:
                with contextlib.suppress(OSError, UnicodeDecodeError):
                    st = os.stat(str(resolved_script))
                    if stat.S_ISREG(st.st_mode) and st.st_size <= _MAX_WORKFLOW_SCRIPT_BYTES:
                        script_text = resolved_script.read_text(encoding="utf-8", errors="ignore")
                        if _command_touches_sensitive_path(
                            script_text,
                            base_cwd=resolved_script.parent,
                            data_dir=self.data_dir,
                            home_dir=self._agy_home_dir,
                        ):
                            return (
                                self._hard_deny(
                                    options,
                                    "Blocked workflow script file referencing protected/sensitive path or credential command.",
                                ),
                                "",
                            )

        cmd = _extract_command_line(tool_call) if (is_shell or _has_explicit_command_input(tool_call)) else ""
        if is_shell and not cmd:
            return self._hard_deny(options, "Empty shell command denied."), ""
        if cmd and _command_touches_sensitive_path(
            cmd,
            base_cwd=base_cwd,
            data_dir=self.data_dir,
            home_dir=self._agy_home_dir,
        ):
            return (
                self._hard_deny(
                    options,
                    "Blocked command referencing protected/sensitive path, Keychain CLI, or credential container.",
                ),
                "",
            )
        return None, cmd

    def _evaluate_workflow_escalation(
        self,
        tool_call: dict[str, Any],
        options: list[dict[str, Any]],
        *,
        paths: Sequence[str],
        inline_scripts: Sequence[str],
        base_cwd: Path,
    ) -> PermissionDecision:
        """Require content-digest-bound single-use user confirmation for `run_workflow` script executions."""
        script_paths = _extract_workflow_script_paths(tool_call)
        wf_ref = (
            script_paths[0]
            if script_paths
            else (paths[0] if paths else (str(tool_call.get("title") or "").strip() or "inline-script"))
        )
        digest_parts: list[str] = []
        for sp in script_paths:
            ok_hash, file_digest = _hash_workflow_script_file(sp, base_cwd=base_cwd)
            if not ok_hash:
                return self._hard_deny(
                    options,
                    f"Workflow ScriptPath '{Path(sp).name}' is unreadable, oversized, or not a regular file.",
                )
            digest_parts.append(f"file:{file_digest}")
        if inline_scripts:
            inline_digest = hashlib.sha256("\0".join(inline_scripts).encode("utf-8")).hexdigest()[:12]
            digest_parts.append(f"inline:{inline_digest}")
        if len(digest_parts) == 1:
            single_digest = digest_parts[0].split(":", 1)[1]
            wf_target = f"run_workflow:{wf_ref}#{single_digest}"
        elif len(digest_parts) > 1:
            combined = hashlib.sha256("\0".join(digest_parts).encode("utf-8")).hexdigest()[:12]
            wf_target = f"run_workflow:{wf_ref}#{combined}"
        else:
            wf_target = f"run_workflow:{wf_ref}"
        if granted := self._try_consume_grant(wf_target, options):
            return granted
        return self._deny_with_escalation(
            tool_call=tool_call,
            options=options,
            reason="Workflow script execution requires explicit user confirmation.",
            command_or_path=wf_target,
        )


class ScopedWorktreePolicy(_GrantAwarePolicyMixin):
    """Permission policy confining Worker & strict-mode Chat writes strictly to an isolated worktree root.

    - Permits read-only inspection strictly within `(worktree_root, *allowed_read_roots)` plus
      single-file reads inside AGY's `mcp/momo/` (with `list_dir` allowed only on `mcp/momo` itself)
      and current session `brain/<session_id>/` (strictly single-file reads only; no directory
      listing or recursive search on `brain/`, excluding secrets and symlinks).
    - Permits file edits/writes ONLY inside `worktree_root` (verified via realpath & anchored tool Cwd).
    - Permits `momo-cli` & MoMo host MCP tools (read + optional local MoMo state ops) and strictly
      non-interpreter local worktree utilities (no python/node/awk/sed inline code execution).
    - Rejects out-of-worktree writes and external/destructive side-effects, recording structured
      `EscalationRecord` entries ONLY for grantable denials and honoring single-use user confirmations
      via `OneTimeGrantStore`. Hard-denied sensitive/protected paths emit `escalation=None`.
    """

    def __init__(
        self,
        worktree_root: Path,
        *,
        momo_cli_path: Path | None = None,
        allowed_read_roots: Sequence[Path] = (),
        allow_momo_cli_writes: bool = True,
        allow_agy_runtime_cache_reads: bool = True,
        data_dir: Path | None = None,
        agy_home_dir: Path | None = None,
        agy_session_id: str = "",
        grant_store: OneTimeGrantStore | None = None,
        scope_id: str = "",
    ) -> None:
        self.worktree_root = _anchor_dir(worktree_root)
        self.momo_cli_path = Path(momo_cli_path) if momo_cli_path else None
        self.allowed_read_roots = tuple(_anchor_dir(r) for r in allowed_read_roots)
        self.allow_momo_cli_writes = allow_momo_cli_writes
        self.allow_agy_runtime_cache_reads = bool(allow_agy_runtime_cache_reads)
        self.data_dir = _anchor_dir(data_dir) if data_dir is not None else None
        self._agy_home_dir = Path(agy_home_dir) if agy_home_dir is not None else None
        self.agy_session_id = str(agy_session_id or "").strip()
        self.grant_store = grant_store
        self.scope_id = str(scope_id or "").strip()

    def _is_allowed_read_path(
        self,
        path_str: str,
        *,
        base_cwd: Path,
        roots: Sequence[Path],
        allow_agy_cache: bool = False,
        allow_mcp_dir: bool = False,
    ) -> bool:
        if any(_path_is_within(path_str, root, base_cwd=base_cwd) for root in roots):
            return True
        if allow_agy_cache and self.allow_agy_runtime_cache_reads and _is_safe_agy_runtime_cache_read(
            path_str,
            base_cwd=base_cwd,
            home_dir=self._agy_home_dir,
            session_id=self.agy_session_id,
            allow_mcp_dir=allow_mcp_dir,
        ):
            return True
        return False

    def evaluate(
        self,
        tool_call: dict[str, Any],
        options: list[dict[str, Any]],
    ) -> PermissionDecision:
        name = str(tool_call.get("name") or "").strip().lower()
        kind = str(tool_call.get("kind") or "").strip().lower()
        tool_cwd, resolved_base = _resolve_tool_cwd(tool_call, self.worktree_root)
        base_cwd = resolved_base if resolved_base is not None else self.worktree_root
        mcp = _extract_mcp_call(tool_call)
        inline_scripts = _extract_inline_scripts(tool_call)
        is_workflow = mcp is None and _is_workflow_tool_call(tool_call, inline_scripts=inline_scripts)
        is_file_mutation = mcp is None and (
            kind in {"edit", "write", "delete"}
            or name in (_MUTATING_TOOL_NAMES - _SHELL_TOOL_NAMES)
        )
        is_shell = _is_shell_tool_call(tool_call, mcp=mcp, is_workflow=is_workflow)
        paths = _extract_tool_paths(tool_call)

        denied, cmd = self._evaluate_sensitive_hard_floor(
            tool_call,
            options,
            tool_cwd=tool_cwd,
            base_cwd=base_cwd,
            paths=paths,
            mcp=mcp,
            is_file_mutation=is_file_mutation,
            is_shell=is_shell,
            inline_scripts=inline_scripts,
        )
        if denied is not None:
            return denied

        # 0. MCP tool calls: allow MoMo host MCP tools cleanly; escalate unknown MCP servers.
        if mcp is not None:
            server, tool, _ = mcp
            if server == "momo":
                if tool in (MOMO_MCP_READONLY_TOOLS | MOMO_MCP_NETWORK_READ_TOOLS):
                    return self._allow_once(options, f"MoMo host MCP tool '{tool}' permitted.")
                if self.allow_momo_cli_writes and tool in MOMO_MCP_WRITE_TOOLS:
                    return self._allow_once(options, f"MoMo host MCP write tool '{tool}' permitted.")
            mcp_target = f"mcp:{server}/{tool}"
            if granted := self._try_consume_grant(mcp_target, options):
                return granted
            return self._deny_with_escalation(
                tool_call=tool_call,
                options=options,
                reason=f"MCP tool '{server}/{tool}' is outside MoMo allowlist and requires confirmation.",
                command_or_path=mcp_target,
            )

        if is_workflow:
            return self._evaluate_workflow_escalation(
                tool_call,
                options,
                paths=paths,
                inline_scripts=inline_scripts,
                base_cwd=base_cwd,
            )

        # 1. File edits / writes / deletes: MUST target paths strictly inside worktree_root.
        if is_file_mutation:
            if not paths:
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason="Mutation tool omitted target path; denied outside verified worktree.",
                    record_grant_pending=False,
                )
            outside_paths = [p for p in paths if not _path_is_within(p, self.worktree_root, base_cwd=base_cwd)]
            if outside_paths:
                if granted := self._try_consume_all_grants(outside_paths, options):
                    return granted
                missing = next((p for p in outside_paths if not self._has_grant(p)), outside_paths[0])
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason=f"Blocked write outside isolated worktree: {missing}",
                    command_or_path=missing,
                )
            return self._allow_once(options, "File mutation within isolated worktree permitted.")

        # 2. Shell execution: allow safe momo-cli & bounded local worktree commands; block external/destructive.
        if is_shell:
            if _EXTERNAL_OR_DESTRUCTIVE_RE.search(cmd) or _CURL_MUTATING_RE.search(cmd):
                if granted := self._try_consume_grant(cmd, options):
                    return granted
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason="External or irreversible command requires explicit user confirmation.",
                    command_or_path=cmd,
                )
            if _RM_DESTRUCTIVE_RE.search(cmd):
                if granted := self._try_consume_grant(cmd, options):
                    return granted
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason="Destructive recursive delete requires explicit user confirmation.",
                    command_or_path=cmd,
                )

            if _is_readonly_momo_cli(cmd, self.momo_cli_path):
                return self._allow_once(options, "Read-only momo-cli query permitted.")
            if self.allow_momo_cli_writes:
                permitted_write, subcmd = _is_permitted_momo_cli_write(cmd, self.momo_cli_path)
                if permitted_write:
                    return self._allow_once(options, f"Local momo-cli '{subcmd}' permitted.")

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

            base_cmd = _extract_allowlisted_base_cmd(tokens[0])
            if base_cmd is None:
                if granted := self._try_consume_grant(cmd, options):
                    return granted
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason=f"Command '{tokens[0]}' is outside worktree allowlist and needs confirmation.",
                    command_or_path=cmd,
                )

            opts_ok, opts_reason = _validate_safe_command_options(base_cmd, tokens)
            if not opts_ok:
                if granted := self._try_consume_grant(cmd, options):
                    return granted
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason=opts_reason,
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

            arg_base_cwd = base_cwd
            if base_cmd == "git":
                git_ok, git_reason, arg_base_cwd = _validate_safe_git_command(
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

            # Inspect EVERY positional arg (including bare-name symlinks!), `--opt=/path`, and `-qf/path`
            # against `arg_base_cwd`, secrets, `.git/` write protection, and `allowed_bases`.
            is_mutating_cmd = base_cmd in _SAFE_WORKTREE_MUTATING_CMDS
            candidate_args = _extract_candidate_arg_paths(tokens[1:], base_cmd=base_cmd)
            for arg in candidate_args:
                if (is_mutating_cmd and _is_write_protected_path(arg, base_cwd=arg_base_cwd)) or _is_sensitive_path(arg, base_cwd=arg_base_cwd):
                    return self._deny_with_escalation(
                        tool_call=tool_call,
                        options=options,
                        reason=f"Command references protected/sensitive path: {Path(arg).name}",
                        command_or_path=cmd,
                        record_grant_pending=False,
                    )
                arg_allowed = (
                    self._is_allowed_read_path(
                        arg,
                        base_cwd=arg_base_cwd,
                        roots=allowed_bases,
                        allow_agy_cache=(base_cmd in _SAFE_CACHE_READ_SHELL_CMDS),
                        allow_mcp_dir=False,
                    )
                    if base_cmd in _SAFE_LOCAL_READ_CMDS
                    else any(_path_is_within(arg, root, base_cwd=arg_base_cwd) for root in allowed_bases)
                )
                if not arg_allowed:
                    if granted := self._try_consume_grant(cmd, options):
                        return granted
                    return self._deny_with_escalation(
                        tool_call=tool_call,
                        options=options,
                        reason=f"Command targets path outside isolated worktree: {arg}",
                        command_or_path=cmd,
                    )

            # macOS/GNU `diff` dereferences symlinks inside compared directories even without `-r`
            # unless `--no-dereference` is explicitly present.
            if base_cmd == "diff":
                opts_before_dd: list[str] = []
                for t in tokens[1:]:
                    if t == "--":
                        break
                    opts_before_dd.append(t)
                if "--no-dereference" not in opts_before_dd:
                    for arg in candidate_args:
                        cand = Path(_normalize_candidate_path(arg)).expanduser()
                        if not cand.is_absolute():
                            cand = arg_base_cwd / cand
                        with contextlib.suppress(OSError):
                            if os.path.isdir(os.path.realpath(str(cand))):
                                if granted := self._try_consume_grant(cmd, options):
                                    return granted
                                return self._deny_with_escalation(
                                    tool_call=tool_call,
                                    options=options,
                                    reason=f"Directory diff on '{arg}' without --no-dereference may follow symlinks and requires confirmation.",
                                    command_or_path=cmd,
                                )

            # Guard `cp src dst_dir` when `dst_dir/<src_name>` is an existing symlink escaping the worktree.
            if base_cmd == "cp" and len(candidate_args) >= 2:
                dst_arg = candidate_args[-1]
                src_args = candidate_args[:-1]
                for i_tok, t in enumerate(tokens[1:]):
                    if t == "--":
                        break
                    if t == "-t" and i_tok + 2 < len(tokens):
                        dst_arg = tokens[i_tok + 2]
                        src_args = [a for a in candidate_args if a != dst_arg]
                        break
                    if t.startswith("--target-directory="):
                        dst_arg = t.split("=", 1)[1]
                        src_args = [a for a in candidate_args if a != dst_arg]
                        break
                dst_cand = Path(_normalize_candidate_path(dst_arg)).expanduser()
                if not dst_cand.is_absolute():
                    dst_cand = arg_base_cwd / dst_cand
                with contextlib.suppress(OSError):
                    dst_real = os.path.realpath(str(dst_cand))
                    if os.path.isdir(dst_real):
                        for src in src_args:
                            src_name = Path(_normalize_candidate_path(src)).name
                            if not src_name:
                                continue
                            dst_entry = os.path.join(dst_real, src_name)
                            if _is_write_protected_path(dst_entry):
                                return self._deny_with_escalation(
                                    tool_call=tool_call,
                                    options=options,
                                    reason=f"Copy destination resolves to protected/sensitive path: {src_name}",
                                    command_or_path=cmd,
                                    record_grant_pending=False,
                                )
                            if not _path_is_within(dst_entry, self.worktree_root):
                                if granted := self._try_consume_grant(cmd, options):
                                    return granted
                                return self._deny_with_escalation(
                                    tool_call=tool_call,
                                    options=options,
                                    reason=f"Copy destination '{src_name}' inside '{dst_arg}' resolves outside isolated worktree.",
                                    command_or_path=cmd,
                                )

            return self._allow_once(options, f"Scoped worktree command '{base_cmd}' permitted.")

        # 3. Read-only tools: MUST extract verifiable paths inside allowed roots (and never secrets).
        if name in _READONLY_TOOL_NAMES or kind in {"read", "search", "list"}:
            if not paths:
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason=f"Read tool '{name or kind}' omitted target path; denied for safety.",
                    record_grant_pending=False,
                )
            read_roots = (self.worktree_root, *self.allowed_read_roots)
            is_recursive_search = name in _RECURSIVE_SEARCH_TOOL_NAMES or kind == "search"
            is_dir_list = (name in {"list_dir", "ls"} or kind == "list") and not is_recursive_search
            is_single_file_read = (
                (name in _SINGLE_FILE_READ_TOOL_NAMES or kind == "read")
                and not is_recursive_search
                and not is_dir_list
            )
            outside_reads = [
                p
                for p in paths
                if not self._is_allowed_read_path(
                    p,
                    base_cwd=base_cwd,
                    roots=read_roots,
                    allow_agy_cache=(is_single_file_read or is_dir_list),
                    allow_mcp_dir=is_dir_list,
                )
            ]
            if outside_reads:
                if granted := self._try_consume_all_grants(outside_reads, options):
                    return granted
                missing = next((p for p in outside_reads if not self._has_grant(p)), outside_reads[0])
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason=f"Blocked read outside allowed workspace: {missing}",
                    command_or_path=missing,
                )
            return self._allow_once(options, "Read-only tool permitted.")

        return self._deny_with_escalation(
            tool_call=tool_call,
            options=options,
            reason=f"Unclassified tool '{name or kind}' requires explicit confirmation.",
            record_grant_pending=False,
        )


class InteractiveChatPolicy(_GrantAwarePolicyMixin):
    """Pluggable foreground interactive chat permission policy aligned with Codex/SuperAgent UX.

    Modes:
    - ``"codex_parity"`` (default): Permits non-sensitive tool calls via ``allow_once`` with zero
      tool-approval popups (including foreground access to shared ``brain/*``, matching Codex parity)
      while enforcing a best-effort client-side sensitive-credential guardrail.
    - ``"confirm_destructive"``: Permits non-sensitive reads, workspace mutations, MoMo MCP tools,
      and routine local/read-only CLI commands; write-protects ``<data>/profile/config.yaml`` against
      silent self-escalation; escalates irreversible/external destructive commands, mutating external
      CLIs, foreign MCP tools, ``run_workflow`` scripts (content-digest bound), and out-of-workspace
      writes via ``OneTimeGrantStore``. For arbitrary shell/interpreters, client-side command
      inspection is a best-effort guardrail; OS-level boundaries rely on ``--sandbox`` and host
      process permissions.

    In all modes, known sensitive credentials (``api-key``, ``auth.json``, ``momo-bridge.json``,
    ``connectors/config.json``, ``relay-*.json``, ``.env*``, ``.ssh``, ``.aws``, ``.gnupg``,
    Keychain files & macOS ``security`` CLI extraction subcommands, ``*.pem``/``*.key``/``*.p12``,
    ``momo-agent-acp/``, ``antigravity-cli/settings.json``, ``oauth_creds.json``, wildcard/directory
    traversal over credential containers/ancestors, and symlinks resolving to them) are silently
    hard-denied (``escalation=None``) and persistent non-``allow_once`` options are NEVER selected.
    """

    def __init__(
        self,
        worktree_root: Path,
        *,
        mode: str = DEFAULT_AGY_CHAT_PERMISSION_MODE,
        allow_momo_cli_writes: bool = True,
        data_dir: Path | None = None,
        agy_home_dir: Path | None = None,
        grant_store: OneTimeGrantStore | None = None,
        scope_id: str = "",
    ) -> None:
        normalized = str(mode or "").strip().lower()
        if normalized not in ("codex_parity", "confirm_destructive"):
            raise ValueError(
                f"InteractiveChatPolicy expects mode 'codex_parity' or 'confirm_destructive', got {mode!r}"
            )
        self.worktree_root = _anchor_dir(worktree_root)
        self.mode = normalized
        self.allow_momo_cli_writes = allow_momo_cli_writes
        self.data_dir = _anchor_dir(data_dir) if data_dir is not None else None
        self._agy_home_dir = Path(agy_home_dir) if agy_home_dir is not None else None
        self.grant_store = grant_store
        self.scope_id = str(scope_id or "").strip()

    def evaluate(
        self,
        tool_call: dict[str, Any],
        options: list[dict[str, Any]],
    ) -> PermissionDecision:
        name = str(tool_call.get("name") or "").strip().lower()
        kind = str(tool_call.get("kind") or "").strip().lower()
        tool_cwd, resolved_base = _resolve_tool_cwd(tool_call, self.worktree_root)
        base_cwd = resolved_base if resolved_base is not None else self.worktree_root
        mcp = _extract_mcp_call(tool_call)
        inline_scripts = _extract_inline_scripts(tool_call)
        is_workflow = mcp is None and _is_workflow_tool_call(tool_call, inline_scripts=inline_scripts)
        is_file_mutation = mcp is None and (
            kind in {"edit", "write", "delete"}
            or name in (_MUTATING_TOOL_NAMES - _SHELL_TOOL_NAMES)
        )
        is_shell = _is_shell_tool_call(tool_call, mcp=mcp, is_workflow=is_workflow)
        paths = _extract_tool_paths(tool_call)

        # ── Shared best-effort client-side sensitive-credential guardrail (all modes) ──
        denied, cmd = self._evaluate_sensitive_hard_floor(
            tool_call,
            options,
            tool_cwd=tool_cwd,
            base_cwd=base_cwd,
            paths=paths,
            mcp=mcp,
            is_file_mutation=is_file_mutation,
            is_shell=is_shell,
            inline_scripts=inline_scripts,
        )
        if denied is not None:
            return denied

        # ── Mode 1: codex_parity (default foreground interactive chat tier) ─────────
        if self.mode == "codex_parity":
            return self._allow_once(
                options,
                f"Interactive chat (codex_parity) permitted non-sensitive tool '{name or kind or 'tool'}' once.",
            )

        # ── Mode 2: confirm_destructive (smooth routine ops, escalate irreversible) ─
        if mcp is not None:
            server, tool, _ = mcp
            if server == "momo":
                if tool in (MOMO_MCP_READONLY_TOOLS | MOMO_MCP_NETWORK_READ_TOOLS):
                    return self._allow_once(options, f"MoMo host MCP tool '{tool}' permitted.")
                if self.allow_momo_cli_writes and tool in MOMO_MCP_WRITE_TOOLS:
                    return self._allow_once(options, f"MoMo host MCP write tool '{tool}' permitted.")
            mcp_target = f"mcp:{server}/{tool}"
            if granted := self._try_consume_grant(mcp_target, options):
                return granted
            return self._deny_with_escalation(
                tool_call=tool_call,
                options=options,
                reason=f"MCP tool '{server}/{tool}' is outside MoMo allowlist and requires confirmation.",
                command_or_path=mcp_target,
            )

        if is_workflow:
            return self._evaluate_workflow_escalation(
                tool_call,
                options,
                paths=paths,
                inline_scripts=inline_scripts,
                base_cwd=base_cwd,
            )

        if is_file_mutation:
            if not paths:
                return self._hard_deny(options, "Mutation tool omitted target path; denied for safety.")
            for p in paths:
                if _is_policy_config_path(p, base_cwd=base_cwd, data_dir=self.data_dir):
                    return self._hard_deny(
                        options,
                        "Blocked write to protected MoMo policy config (profile/config.yaml) in confirm_destructive mode.",
                    )
            outside_paths = [p for p in paths if not _path_is_within(p, self.worktree_root, base_cwd=base_cwd)]
            if outside_paths:
                if granted := self._try_consume_all_grants(outside_paths, options):
                    return granted
                missing = next((p for p in outside_paths if not self._has_grant(p)), outside_paths[0])
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason=f"Write outside workspace requires confirmation: {missing}",
                    command_or_path=missing,
                )
            return self._allow_once(options, "File mutation within workspace permitted.")

        if is_shell:
            if _command_mutates_policy_config(cmd, base_cwd=base_cwd, data_dir=self.data_dir):
                return self._hard_deny(
                    options,
                    "Blocked shell mutation of protected MoMo policy config (profile/config.yaml) in confirm_destructive mode.",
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
            if _RM_DESTRUCTIVE_RE.search(cmd):
                if granted := self._try_consume_grant(cmd, options):
                    return granted
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason="Destructive recursive delete requires explicit user confirmation.",
                    command_or_path=cmd,
                )
            if _is_mutating_external_cli(cmd):
                if granted := self._try_consume_grant(cmd, options):
                    return granted
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason="External write CLI command requires explicit user confirmation.",
                    command_or_path=cmd,
                )
            return self._allow_once(options, "Interactive chat (confirm_destructive) permitted local command once.")

        return self._allow_once(
            options,
            f"Interactive chat (confirm_destructive) permitted non-destructive tool '{name or kind or 'tool'}' once.",
        )


def build_chat_policy(
    worktree_root: Path,
    *,
    mode: str | None = None,
    momo_cli_path: Path | None = None,
    allowed_read_roots: Sequence[Path] = (),
    allow_momo_cli_writes: bool = True,
    allow_agy_runtime_cache_reads: bool = True,
    data_dir: Path | None = None,
    agy_home_dir: Path | None = None,
    agy_session_id: str = "",
    grant_store: OneTimeGrantStore | None = None,
    scope_id: str = "",
) -> PermissionPolicy:
    """Construct the configured foreground chat `PermissionPolicy` (`codex_parity` | `confirm_destructive` | `strict`)."""
    resolved_mode, _ = normalize_chat_permission_mode(mode)
    if resolved_mode == "strict":
        return ScopedWorktreePolicy(
            worktree_root,
            momo_cli_path=momo_cli_path,
            allowed_read_roots=allowed_read_roots,
            allow_momo_cli_writes=allow_momo_cli_writes,
            allow_agy_runtime_cache_reads=allow_agy_runtime_cache_reads,
            data_dir=data_dir,
            agy_home_dir=agy_home_dir,
            agy_session_id=agy_session_id,
            grant_store=grant_store,
            scope_id=scope_id,
        )
    return InteractiveChatPolicy(
        worktree_root,
        mode=resolved_mode,
        allow_momo_cli_writes=allow_momo_cli_writes,
        data_dir=data_dir,
        agy_home_dir=agy_home_dir,
        grant_store=grant_store,
        scope_id=scope_id,
    )


_MD_CONTAINER_MARKERS_RE = re.compile(r"^(?:[ ]{0,3}(?:>[ \t]?|(?:[-*+]|\d{1,9}[.)])[ \t]+))*")
_MD_ANY_CONTAINER_PREFIX_RE = re.compile(r"^(?:[ \t]*(?:>[ \t]?|(?:[-*+]|\d{1,9}[.)])[ \t]+))*[ \t]*")
_OPENING_FENCE_RE = re.compile(r"^(`{3,}|~{3,})[ \t]*(.*)$")
_CM_BACKSLASH_ESC_RE = re.compile(r"\\([!\"#$%&'()*+,\-./:;<=>?@\[\\\]^_`{|}~])")
_RAW_HTML_PRE_CODE_RE = re.compile(r"<pre\b[^>]*>[\s\S]*?<code\b[^>]*>[\s\S]*?</pre>", re.IGNORECASE)


def _leading_indent_columns(text: str) -> tuple[int, str]:
    """Return `(indent_columns, rest)` measuring spaces and 4-column CommonMark tab stops."""
    cols = 0
    pos = 0
    n = len(text)
    while pos < n and text[pos] in (" ", "\t"):
        if text[pos] == "\t":
            cols += 4 - (cols % 4)
        else:
            cols += 1
        pos += 1
    return cols, text[pos:]


def _match_fence_opener(line: str) -> tuple[str, str, int, str, str, str, bool] | None:
    """Parse a Markdown fenced code block opener line with asymmetric fail-closed indent rules.

    Returns `(prefix, fence_char, fence_len, info, raw_lang, decoded_lang, valid_non_choice_indent)`:
    - Non-`momo-choices` fences ONLY open when indentation after container markers (`>`, list markers)
      is `<= 3` columns (CommonMark: 4+ spaces or a leading tab is an indented code block, never a fence!).
    - `momo-choices` fences match at ANY indentation (including nested list continuations at 4+ spaces)
      so no parser differential can ever hide a real `momo-choices` block from sanitization.
    """
    m_strict = _MD_CONTAINER_MARKERS_RE.match(line)
    strict_prefix = m_strict.group(0) if m_strict else ""
    indent_cols, strict_rest = _leading_indent_columns(line[len(strict_prefix) :])
    m_strict_open = _OPENING_FENCE_RE.match(strict_rest)
    if m_strict_open and indent_cols <= 3:
        fence_str = m_strict_open.group(1)
        fence_char = fence_str[0]
        info = m_strict_open.group(2)
        if not (fence_char == "`" and "`" in info):
            raw_lang, decoded_lang = _normalize_fence_lang(info)
            return strict_prefix, fence_char, len(fence_str), info, raw_lang, decoded_lang, True

    m_any = _MD_ANY_CONTAINER_PREFIX_RE.match(line)
    any_prefix = m_any.group(0) if m_any else ""
    any_rest = line[len(any_prefix) :]
    m_any_open = _OPENING_FENCE_RE.match(any_rest)
    if m_any_open:
        fence_str = m_any_open.group(1)
        fence_char = fence_str[0]
        info = m_any_open.group(2)
        if not (fence_char == "`" and "`" in info):
            raw_lang, decoded_lang = _normalize_fence_lang(info)
            if decoded_lang in ("momo-choices", "language-momo-choices"):
                return any_prefix, fence_char, len(fence_str), info, raw_lang, decoded_lang, False

    return None


def _strip_blockquote_depth(line: str, depth: int) -> tuple[bool, str]:
    """Strip up to `depth` leading Markdown blockquote `>` markers; returns `(matched_depth, rest)`."""
    rest = line
    matched = 0
    while matched < depth:
        m = re.match(r"^[ \t]*>[ \t]?", rest)
        if not m:
            return False, line
        rest = rest[m.end() :]
        matched += 1
    return True, rest


def _normalize_fence_lang(info: str) -> tuple[str, str]:
    """Return `(raw_lang_token, decoded_lang_token)` decoding CommonMark escapes and HTML entities."""
    raw_token = (info or "").strip().split(None, 1)[0] if (info or "").strip() else ""
    if not raw_token:
        return "", ""
    decoded = _CM_BACKSLASH_ESC_RE.sub(r"\1", raw_token)
    decoded = html.unescape(decoded)
    decoded = _CM_BACKSLASH_ESC_RE.sub(r"\1", decoded).strip().lower()
    return raw_token.lower(), decoded


def _contains_confirm_prefix(value: Any) -> bool:
    """Recursively scan any JSON value (strings, dict keys/values, lists) for `_CONFIRM_PREFIX`."""
    if isinstance(value, str):
        return _CONFIRM_PREFIX in value
    if isinstance(value, dict):
        return any(_contains_confirm_prefix(k) or _contains_confirm_prefix(v) for k, v in value.items())
    if isinstance(value, (list, tuple)):
        return any(_contains_confirm_prefix(item) for item in value)
    return False


def _choice_option_forges_confirm_prefix(entry: Any) -> bool:
    return _contains_confirm_prefix(entry)


def _sanitize_momo_choices_block(
    orig_lines: list[str],
    body_lines: list[str],
    *,
    obfuscated_info: bool,
) -> tuple[bool, list[str]]:
    """Validate and sanitize one matched `momo-choices` fence block (fail-closed on malformed/obfuscated)."""
    if obfuscated_info:
        return True, []
    body = "\n".join(body_lines).strip()
    try:
        parsed = json.loads(body)
    except (ValueError, TypeError):
        return True, []
    if not isinstance(parsed, dict):
        return True, []
    # Recursive top-level confirmation forgery check across all non-option fields
    # (protects `decision` and `choice` cards, including `summary`, `detail`, `meta`, etc.).
    for top_key, top_val in parsed.items():
        if top_key == "options":
            continue
        if _contains_confirm_prefix(top_key) or _contains_confirm_prefix(top_val):
            return True, []
    is_decision = str(parsed.get("kind") or "").strip().lower() == "decision"
    raw_options = parsed.get("options")
    if is_decision and raw_options is None:
        title = str(parsed.get("title") or parsed.get("question") or "").strip()
        if not title:
            return True, []
        return False, orig_lines
    if not isinstance(raw_options, list):
        return True, []
    kept = [opt for opt in raw_options if not _choice_option_forges_confirm_prefix(opt)]
    if len(kept) == len(raw_options):
        return False, orig_lines
    if not kept:
        return True, []
    updated = dict(parsed)
    updated["options"] = kept
    return True, ["```momo-choices", json.dumps(updated, ensure_ascii=False), "```"]


def sanitize_model_momo_choices(text: str) -> str:
    """Strip any model-authored `momo-choices` block attempting to forge `_CONFIRM_PREFIX` or obfuscate fence syntax.

    Handles CommonMark blockquotes/lists, backslash escapes (`momo\\-choices`), HTML entities
    (`momo&#45;choices`), JSON `\\uXXXX` escapes, malformed/unparseable choice blocks (fail-closed),
    and raw `<pre><code class="language-momo-choices">` HTML tags. Host-generated escalation cards
    MUST be appended AFTER calling this function.
    """
    if not text:
        return text

    modified = False

    def _strip_raw_html_choice(match: re.Match[str]) -> str:
        nonlocal modified
        raw_html = match.group(0)
        if "momo-choices" in html.unescape(raw_html).lower():
            modified = True
            return ""
        return raw_html

    working = _RAW_HTML_PRE_CODE_RE.sub(_strip_raw_html_choice, text)

    lines = working.splitlines()
    out: list[str] = []
    idx = 0
    total = len(lines)
    while idx < total:
        line = lines[idx]
        opened = _match_fence_opener(line)
        if opened is None:
            out.append(line)
            idx += 1
            continue

        prefix, fence_char, fence_len, _info, raw_lang, decoded_lang, valid_non_choice = opened
        is_momo_choice = decoded_lang in ("momo-choices", "language-momo-choices")
        if not is_momo_choice and not valid_non_choice:
            out.append(line)
            idx += 1
            continue

        bq_depth = prefix.count(">")
        closing_re = re.compile(rf"^{re.escape(fence_char)}{{{fence_len},}}[ \t]*$")

        orig_block: list[str] = [line]
        body_lines: list[str] = []
        idx += 1
        while idx < total:
            cur = lines[idx]
            if bq_depth > 0:
                ok_bq, inner = _strip_blockquote_depth(cur, bq_depth)
                if not ok_bq:
                    break
            else:
                inner = cur
            stripped_inner = inner.lstrip(" \t")
            if closing_re.match(stripped_inner):
                orig_block.append(cur)
                idx += 1
                break
            if not is_momo_choice:
                # Defense-in-depth: never allow a non-`momo-choices` fence state to swallow a line
                # whose container-stripped decoded info string opens a `momo-choices` block.
                nested = _match_fence_opener(cur)
                if nested is not None and nested[5] in ("momo-choices", "language-momo-choices"):
                    break
            orig_block.append(cur)
            body_lines.append(inner)
            idx += 1

        if not is_momo_choice:
            out.extend(orig_block)
            continue

        obfuscated = raw_lang != "momo-choices"
        block_changed, replacement = _sanitize_momo_choices_block(
            orig_block,
            body_lines,
            obfuscated_info=obfuscated,
        )
        if block_changed:
            modified = True
        out.extend(replacement)

    if not modified:
        return text
    cleaned = "\n".join(out)
    return re.sub(r"\n{3,}", "\n\n", cleaned).strip()


def format_escalations_as_momo_choices(escalations: Sequence[EscalationRecord]) -> str:
    """Render policy-blocked out-of-scope or external actions as a native `momo-choices` card."""
    if not escalations:
        return ""
    options: list[dict[str, str]] = []
    seen_labels: set[str] = set()
    for esc in escalations[:3]:
        grant_id = str(esc.grant_id or "").strip()
        if not _GRANT_ID_RE.match(grant_id):
            continue
        target = _normalize_grant_target(esc.command_or_path or esc.title)
        if not target:
            continue
        # Keep user-visible label clean while binding the reply to the host-only `grant_id`.
        label = f"允许执行：{target}"
        if label in seen_labels:
            continue
        seen_labels.add(label)
        options.append({
            "label": label,
            "detail": esc.reason[:80],
            "reply": f"{_CONFIRM_PREFIX}[#{grant_id}] {target}",
        })
    if not options:
        return ""
    card = {
        "kind": "action_confirm",
        "title": "以下操作涉及工作区外改动或外部影响，是否确认继续？",
        "multi": False,
        "options": options,
        "submit_label": "确认执行",
        "dismiss_label": "先不用",
    }
    return "```momo-choices\n" + json.dumps(card, ensure_ascii=False) + "\n```"

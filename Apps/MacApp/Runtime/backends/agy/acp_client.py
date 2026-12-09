"""Resilient ACP v1 stdio JSON-RPC 2.0 client & deterministic client-side permission policies.

Always launches `agy acp --stdio --disable-telemetry --sandbox` with process-group isolation
and enforces client-side `session/request_permission` gates before any tool execution.
"""
from __future__ import annotations

from collections import deque
from collections.abc import Callable, Sequence
import contextlib
from dataclasses import dataclass, field
import itertools
import json
import os
from pathlib import Path
import re
import shlex
import signal
import subprocess
import threading
import time
from typing import Any, Protocol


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


def _pick_option_id(options: list[dict[str, Any]], *, allow: bool) -> str | None:
    want = "allow" if allow else "reject"
    for opt in options:
        if not isinstance(opt, dict):
            continue
        kind = str(opt.get("kind") or "").lower()
        oid = str(opt.get("optionId") or "").strip()
        if oid and want in kind:
            return oid
    for opt in options:
        if not isinstance(opt, dict):
            continue
        oid = str(opt.get("optionId") or "").strip()
        name = str(opt.get("name") or "").lower()
        if allow and oid and ("allow" in oid.lower() or "allow" in name):
            return oid
        if not allow and oid and ("deny" in oid.lower() or "reject" in oid.lower() or "deny" in name):
            return oid
    return None


def _decision_to_rpc_result(decision: PermissionDecision, options: list[dict[str, Any]]) -> dict[str, Any]:
    oid = decision.option_id or _pick_option_id(options, allow=decision.allow)
    if oid:
        return {"outcome": {"outcome": "selected", "optionId": oid}}
    return {"outcome": {"outcome": "cancelled"}}


def _extract_tool_paths(tool_call: dict[str, Any]) -> list[str]:
    paths: list[str] = []
    args = tool_call.get("args") if isinstance(tool_call.get("args"), dict) else {}
    raw = tool_call.get("rawInput") if isinstance(tool_call.get("rawInput"), dict) else {}
    for mapping in (args, raw):
        for key in (
            "Path",
            "path",
            "TargetFile",
            "target_file",
            "file_path",
            "FilePath",
            "AbsolutePath",
            "DirectoryPath",
            "SearchPath",
            "SourcePath",
            "DestinationPath",
        ):
            val = mapping.get(key)
            if isinstance(val, str) and val.strip():
                paths.append(val.strip())
    for loc in tool_call.get("locations") or ():
        if isinstance(loc, dict) and isinstance(loc.get("path"), str) and loc["path"].strip():
            paths.append(loc["path"].strip())
    for item in tool_call.get("content") or ():
        if isinstance(item, dict) and isinstance(item.get("path"), str) and item["path"].strip():
            paths.append(item["path"].strip())
    return list(dict.fromkeys(paths))


def _extract_command_line(tool_call: dict[str, Any]) -> str:
    args = tool_call.get("args") if isinstance(tool_call.get("args"), dict) else {}
    raw = tool_call.get("rawInput") if isinstance(tool_call.get("rawInput"), dict) else {}
    for mapping in (args, raw):
        for key in ("CommandLine", "command", "cmd", "command_line"):
            val = mapping.get(key)
            if isinstance(val, str) and val.strip():
                return val.strip()
    return str(tool_call.get("title") or "").strip()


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
})


def _is_sensitive_path(path_str: str) -> bool:
    try:
        resolved = Path(os.path.realpath(os.path.expanduser(path_str)))
    except OSError:
        return True
    parts_lower = {p.lower() for p in resolved.parts}
    name_lower = resolved.name.lower()
    if name_lower in _SENSITIVE_PATH_PARTS or bool(parts_lower & _SENSITIVE_PATH_PARTS):
        return True
    if name_lower.endswith((".pem", ".key", ".p12")):
        return True
    return False


def _path_is_within(path_str: str, root: Path, *, base_cwd: Path | None = None) -> bool:
    try:
        candidate = Path(path_str).expanduser()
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

_SHELL_METACHAR_RE = re.compile(r"[;&|`$\n\r<>]")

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
    "life-illustrations",
    "pulse-config",
})

_WRITE_MOMO_CLI_SUBCMDS = frozenset({
    "today-todos",
    "notebook",
    "remember",
    "relabel-speakers",
    "connectors",
    "web-search",
    "web-extract",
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

_SAFE_LOCAL_READ_CMDS = frozenset({
    "ls",
    "cat",
    "head",
    "tail",
    "wc",
    "pwd",
    "rg",
    "grep",
    "find",
    "file",
    "stat",
    "diff",
})

_SAFE_WORKTREE_CMDS = _SAFE_LOCAL_READ_CMDS | frozenset({
    "python3",
    "python",
    "pytest",
    "uv",
    "git",
    "mkdir",
    "cp",
    "mv",
    "touch",
    "echo",
    "printf",
    "sed",
    "awk",
    "sort",
    "uniq",
    "node",
    "swift",
})


def _parse_momo_cli_command(cmd: str, momo_cli_path: Path | None) -> tuple[bool, str, list[str]]:
    """Return (is_momo_cli, subcommand, rest_tokens) if cmd invokes MoMo's CLI safely without shell chaining."""
    if not cmd or _SHELL_METACHAR_RE.search(cmd):
        return False, "", []
    try:
        tokens = shlex.split(cmd)
    except ValueError:
        return False, "", []
    if len(tokens) < 2:
        return False, "", []
    exe = tokens[0]
    exe_name = Path(exe).name
    is_cli = exe_name == "momo-cli"
    if momo_cli_path is not None:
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
        # Reject mutating flags on pulse-config or life-illustrations.
        if subcmd == "pulse-config" and any(t.startswith("--") for t in rest):
            return False
        if subcmd == "life-illustrations" and any(t == "--regenerate" for t in rest):
            return False
        return True
    if subcmd == "notebook":
        return bool(rest and rest[0].lower() in ("list", "read"))
    if subcmd == "today-todos":
        return not rest or rest[0].lower() == "list"
    if subcmd == "connectors":
        blocked_actions = {"mute", "unmute", "disconnect", "policy-upsert", "policy-delete", "start-feishu-oauth"}
        for idx, tok in enumerate(rest):
            if tok == "--action" and idx + 1 < len(rest) and rest[idx + 1].lower() in blocked_actions:
                return False
        return True
    return False


class DenyAllPolicy:
    """Auto-rejects every tool permission request (used for pure oneshot & curator turns)."""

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


class ReadOnlyPolicy:
    """Strict read-only policy for Dream memory review and ambient triage.

    Allows read-only file inspection (excluding sensitive credentials) and strictly
    read-only `momo-cli` queries. Auto-rejects ALL file writes, edits, deletes,
    arbitrary shell execution, and external mutations.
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
            for p in paths:
                if _is_sensitive_path(p):
                    return PermissionDecision(
                        allow=False,
                        reason=f"Read-only policy blocked access to sensitive path: {Path(p).name}",
                        option_id=_pick_option_id(options, allow=False),
                    )
                if self.allowed_read_roots and not any(_path_is_within(p, root) for root in self.allowed_read_roots):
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

    - Permits read-only inspection (excluding sensitive credentials).
    - Permits file edits/writes ONLY inside `worktree_root` (verified via realpath).
    - Permits `momo-cli` (read + optional local MoMo state ops) and safe local worktree commands.
    - Rejects out-of-worktree writes and external/destructive side-effects, recording structured
      `EscalationRecord` entries so callers can surface native `momo-choices` confirmation cards.
    """

    def __init__(
        self,
        worktree_root: Path,
        *,
        momo_cli_path: Path | None = None,
        allowed_read_roots: Sequence[Path] = (),
        allow_momo_cli_writes: bool = True,
    ) -> None:
        self.worktree_root = Path(worktree_root)
        self.momo_cli_path = Path(momo_cli_path) if momo_cli_path else None
        self.allowed_read_roots = tuple(Path(r) for r in allowed_read_roots)
        self.allow_momo_cli_writes = allow_momo_cli_writes

    def _deny_with_escalation(
        self,
        *,
        tool_call: dict[str, Any],
        options: list[dict[str, Any]],
        reason: str,
        command_or_path: str = "",
    ) -> PermissionDecision:
        name = str(tool_call.get("name") or "").strip() or "tool"
        kind = str(tool_call.get("kind") or "").strip() or "unknown"
        title = str(tool_call.get("title") or name).strip()[:120]
        esc = EscalationRecord(
            tool_name=name,
            kind=kind,
            title=title,
            reason=reason,
            command_or_path=command_or_path[:240],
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

        # 1. File edits / writes / deletes: MUST target paths strictly inside worktree_root.
        if kind in {"edit", "write", "delete"} or name in (_MUTATING_TOOL_NAMES - {"run_command", "bash", "shell", "terminal"}):
            paths = _extract_tool_paths(tool_call)
            if not paths:
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason="Mutation tool omitted target path; denied outside verified worktree.",
                )
            for p in paths:
                if _is_sensitive_path(p):
                    return self._deny_with_escalation(
                        tool_call=tool_call,
                        options=options,
                        reason=f"Blocked write to sensitive file: {Path(p).name}",
                        command_or_path=p,
                    )
                if not _path_is_within(p, self.worktree_root, base_cwd=self.worktree_root):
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
                )
            if _EXTERNAL_OR_DESTRUCTIVE_RE.search(cmd) or _CURL_MUTATING_RE.search(cmd):
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason="External or irreversible command requires explicit user confirmation.",
                    command_or_path=cmd,
                )
            # Block rm targeting outside worktree or recursive force deletes.
            if re.search(r"\brm\s+-[a-zA-Z]*r[a-zA-Z]*f|\brm\s+-[a-zA-Z]*f[a-zA-Z]*r", cmd):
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
            is_cli, subcmd, _ = _parse_momo_cli_command(cmd, self.momo_cli_path)
            if is_cli and self.allow_momo_cli_writes and subcmd in _WRITE_MOMO_CLI_SUBCMDS:
                return PermissionDecision(
                    allow=True,
                    reason=f"Local momo-cli '{subcmd}' permitted.",
                    option_id=_pick_option_id(options, allow=True),
                )

            # Disallow shell chaining/redirection outside safe single-command invocations.
            if _SHELL_METACHAR_RE.search(cmd):
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason="Chained or redirected shell command requires user confirmation.",
                    command_or_path=cmd,
                )
            try:
                tokens = shlex.split(cmd)
            except ValueError:
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason="Unparseable shell command denied.",
                    command_or_path=cmd,
                )
            if not tokens:
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason="Empty shell command denied.",
                    command_or_path=cmd,
                )
            base_cmd = Path(tokens[0]).name.lower()
            if base_cmd not in _SAFE_WORKTREE_CMDS:
                return self._deny_with_escalation(
                    tool_call=tool_call,
                    options=options,
                    reason=f"Command '{base_cmd}' is outside worktree allowlist and needs confirmation.",
                    command_or_path=cmd,
                )
            # Reject explicit absolute paths outside the worktree (or sensitive paths) in command args.
            for arg in tokens[1:]:
                if arg.startswith("-"):
                    continue
                if arg.startswith(("/", "~")) or ".." in Path(arg).parts:
                    if _is_sensitive_path(arg):
                        return self._deny_with_escalation(
                            tool_call=tool_call,
                            options=options,
                            reason=f"Command references sensitive path: {Path(arg).name}",
                            command_or_path=cmd,
                        )
                    allowed_bases = (self.worktree_root, *self.allowed_read_roots) if base_cmd in _SAFE_LOCAL_READ_CMDS else (self.worktree_root,)
                    if not any(_path_is_within(arg, root, base_cwd=self.worktree_root) for root in allowed_bases):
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

        # 3. Read-only tools.
        if name in _READONLY_TOOL_NAMES or kind in {"read", "search", "list"}:
            for p in _extract_tool_paths(tool_call):
                if _is_sensitive_path(p):
                    return self._deny_with_escalation(
                        tool_call=tool_call,
                        options=options,
                        reason=f"Blocked reading sensitive path: {Path(p).name}",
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
        )


def format_escalations_as_momo_choices(escalations: Sequence[EscalationRecord]) -> str:
    """Render policy-blocked out-of-scope or external actions as a native `momo-choices` card."""
    if not escalations:
        return ""
    options: list[dict[str, str]] = []
    seen_labels: set[str] = set()
    for esc in escalations[:3]:
        target = esc.command_or_path or esc.title
        short_target = target if len(target) <= 48 else target[:45] + "..."
        label = f"允许执行：{short_target}"
        if label in seen_labels:
            continue
        seen_labels.add(label)
        options.append({
            "label": label,
            "detail": esc.reason[:80],
            "reply": f"我确认授权执行这一项：{target}",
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
    ) -> None:
        self._binary = binary
        self._cwd = Path(cwd) if cwd is not None else Path.cwd()
        self._env = dict(env) if env is not None else None
        self._extra_args = tuple(extra_args)
        self._cmd_override = tuple(cmd_override) if cmd_override is not None else None
        self._proc: subprocess.Popen[str] | None = None
        self._req_counter = itertools.count(1)
        self._write_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._pending: dict[Any, tuple[threading.Event, dict[str, Any]]] = {}
        self._session_policies: dict[str, PermissionPolicy] = {}
        self._session_escalations: dict[str, list[EscalationRecord]] = {}
        self._session_update_hooks: dict[str, Callable[[dict[str, Any]], None]] = {}
        self._stderr_tail: deque[str] = deque(maxlen=100)
        self._initialized = False
        self._agent_info: dict[str, Any] = {}
        self._agent_capabilities: dict[str, Any] = {}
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
    def stderr_tail(self) -> list[str]:
        return list(self._stderr_tail)

    def _build_command(self) -> list[str]:
        if self._cmd_override is not None:
            return list(self._cmd_override)
        from .auth import find_agy_binary

        cli = self._binary or find_agy_binary()
        if not cli:
            raise AcpError("Antigravity CLI (agy) binary not found")
        # Always enforce --sandbox and --disable-telemetry on every official ACP launch.
        return [cli, "acp", "--stdio", "--disable-telemetry", "--sandbox", *self._extra_args]

    def start(self, *, init_timeout: float = 30.0) -> dict[str, Any]:
        """Spawn the ACP process (if not running) and complete the v1 `initialize` handshake."""
        if self.alive and self._initialized:
            return self._agent_capabilities
        self.close()
        self._closed = False
        self._cwd.mkdir(parents=True, exist_ok=True)
        cmd = self._build_command()
        self._proc = subprocess.Popen(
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
        threading.Thread(target=self._read_stdout_loop, name="agy-acp-stdout", daemon=True).start()
        threading.Thread(target=self._read_stderr_loop, name="agy-acp-stderr", daemon=True).start()
        result = self._rpc(
            "initialize",
            {
                "protocolVersion": 1,
                "clientCapabilities": {},
                "clientInfo": {"name": "MoMoAgent", "version": "1.0.0"},
            },
            timeout=init_timeout,
        )
        self._agent_info = dict(result.get("agentInfo") or {})
        self._agent_capabilities = dict(result.get("agentCapabilities") or {})
        self._initialized = True
        return result

    def _send_frame(self, payload: dict[str, Any]) -> None:
        proc = self._proc
        if proc is None or proc.stdin is None or proc.poll() is not None:
            raise AcpProcessExitedError("ACP process is not running")
        encoded = json.dumps(payload, ensure_ascii=False) + "\n"
        with self._write_lock:
            try:
                proc.stdin.write(encoded)
                proc.stdin.flush()
            except (BrokenPipeError, OSError) as exc:
                raise AcpProcessExitedError(f"Failed writing to ACP stdin: {exc}") from exc

    def _read_stderr_loop(self) -> None:
        proc = self._proc
        if proc is None or proc.stderr is None:
            return
        with contextlib.suppress(Exception):
            for line in proc.stderr:
                text = line.rstrip()
                if text:
                    self._stderr_tail.append(text[:500])

    def _read_stdout_loop(self) -> None:
        proc = self._proc
        if proc is None or proc.stdout is None:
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
                self._dispatch_incoming(msg)
        finally:
            self._fail_all_pending(
                AcpProcessExitedError(
                    f"ACP process exited (code={proc.poll()}): {'; '.join(list(self._stderr_tail)[-3:])}"
                )
            )

    def _fail_all_pending(self, exc: Exception) -> None:
        with self._state_lock:
            pending = list(self._pending.values())
            self._pending.clear()
        for ev, box in pending:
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
                ev, box = entry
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
    ) -> dict[str, Any]:
        rid = next(self._req_counter)
        ev = threading.Event()
        box: dict[str, Any] = {}
        with self._state_lock:
            self._pending[rid] = (ev, box)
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
        """Create a new ACP session with optional `_meta.antigravity.systemPrompt.append` and model."""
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
        result = self._rpc("session/new", params, timeout=timeout)
        sid = str(result.get("sessionId") or "").strip()
        if not sid:
            raise AcpError("ACP session/new returned empty sessionId")
        if model.strip():
            self.set_model(sid, model.strip())
        if mode.strip():
            with contextlib.suppress(AcpRpcError):
                self.set_config_option(sid, "mode", mode.strip())
        return sid

    def resume_session(
        self,
        session_id: str,
        *,
        cwd: Path | None = None,
        timeout: float = 30.0,
    ) -> dict[str, Any]:
        """Resume an existing ACP session, falling back to `session/load` if needed."""
        if not self.alive or not self._initialized:
            self.start()
        params = {"sessionId": session_id, "cwd": str((cwd or self._cwd).resolve()), "mcpServers": []}
        try:
            return self._rpc("session/resume", params, timeout=timeout)
        except AcpRpcError as exc:
            if exc.code == -32601:
                return self._rpc("session/load", params, timeout=timeout)
            raise

    def set_model(self, session_id: str, model_id: str, *, timeout: float = 15.0) -> None:
        """Switch session model via `session/set_model`, falling back to `set_config_option`."""
        try:
            self._rpc("session/set_model", {"sessionId": session_id, "modelId": model_id}, timeout=timeout)
            return
        except AcpRpcError:
            base, effort = _split_model_and_effort(model_id)
            self.set_config_option(session_id, "model", base, timeout=timeout)
            if effort:
                with contextlib.suppress(AcpRpcError):
                    self.set_config_option(session_id, "thought_level", effort, timeout=timeout)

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
        self._fail_all_pending(AcpProcessExitedError("ACP client closed"))

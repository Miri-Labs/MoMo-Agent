"""Resilient ACP v1 stdio JSON-RPC 2.0 client for Antigravity (`agy`).

Launches `agy acp --stdio --disable-telemetry --dangerously-skip-permissions
--include-default-customizations=false` with a MoMo-owned isolated `--cli_dir_name`
settings directory and clean process-group teardown (matching Codex / DSH SuperAgent's
`danger-full-access` execution model without fragile client-side command regex policies).
"""
from __future__ import annotations

from collections import deque
from collections.abc import Callable, Sequence
import contextlib
from dataclasses import dataclass, field
import inspect
import itertools
import json
import logging
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import threading
import time
from typing import Any, NoReturn, TypeVar

from .policies import (
    CHAT_ROUTER_MCP_TOOLS,
    DREAM_MCP_READ_TOOLS,
    MOMO_MCP_NETWORK_READ_TOOLS,
    MOMO_MCP_READONLY_TOOLS,
    MOMO_MCP_WRITE_TOOLS,
    AllowAllPolicy,
    DenyAllPolicy,
    ImageGeneratorOnlyPolicy,
    McpOnlyPolicy,
    PermissionDecision,
    PermissionPolicy,
    _decision_to_rpc_result,
    _pick_option_id,
)

DEFAULT_AGY_CLI_DIR_NAME = "momo-agent-acp"
DEFAULT_COLD_START_RETRIES = 2
DEFAULT_COLD_START_BACKOFFS: tuple[float, ...] = (0.5, 1.5)
DEFAULT_LIVENESS_POLL_INTERVAL = 5.0
DEFAULT_MAX_SILENT_MULTIPLIER = 6.0
DEFAULT_POST_COMPLETE_MAX_MULTIPLIER = 3.0
_LOG_PROGRESS_READ_CHUNK_BYTES = 262_144
_LOG_PROGRESS_PARTIAL_MAX_CHARS = 4096
# Execution-only markers written by `agy acp` during real parent/subagent turns.
# Periodic background housekeeping (`loadCodeAssist`, `fetchAvailableModels`,
# `listExperiments`, `fetchConfig`, `[RemoteControl]`, `token refreshed`) is
# intentionally excluded so a truly wedged session still trips `idle_timeout`.
_ACTIVE_ACP_LOG_MARKERS: tuple[str, ...] = (
    ":streamGenerateContent",
    ":generateContent",
    "Created conversation ",
    "Sending user message to conversation ",
    "Tool confirmation for conversation ",
    "SEND_USER_CASCADE_MESSAGE_LATENCY",
)
_ACTIVE_ACP_LOG_MARKERS_BYTES: tuple[bytes, ...] = tuple(m.encode("ascii") for m in _ACTIVE_ACP_LOG_MARKERS)
_T = TypeVar("_T")
_log = logging.getLogger("momo.agy_acp")

_MODEL_CATALOG_ERROR_TOKENS: tuple[str, ...] = (
    "unknown model",
    "model config",
    "loadcodeassist",
    "load code assist",
)
_TRANSIENT_RPC_TOKENS: tuple[str, ...] = (
    "eof",
    "timeout",
    "deadline",
    "temporar",
    "unavailable",
) + _MODEL_CATALOG_ERROR_TOKENS
_MISSING_SESSION_TOKENS: tuple[str, ...] = (
    "not found",
    "no such",
    "does not exist",
    "unknown session",
    "invalid session",
    "corrupt",
    "expired",
)
_PERMANENT_ACP_MARKERS: tuple[str, ...] = (
    "quota",
    "resource_exhausted",
    "credits exhausted",
    "capacity exhausted",
    "not logged in",
    "unauthenticated",
    "unauthorized",
    "invalid_api_key",
    "permission denied",
    "binary not found",
)

_ISOLATED_CLI_SETTINGS: dict[str, Any] = {
    "toolPermission": "ask",
    "agentMode": "default",
}


def ensure_isolated_agy_cli_dir(
    cli_dir_name: str = DEFAULT_AGY_CLI_DIR_NAME,
    *,
    home_dir: Path | None = None,
) -> Path:
    """Create a MoMo-owned `agy` CLI settings directory isolated from global `~/.gemini` settings."""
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
    """Raised when an ACP RPC call exceeds its total or idle deadline."""

    def __init__(self, message: str, *, reason: str = "timeout") -> None:
        super().__init__(message)
        self.reason = reason


@dataclass
class AcpTurnResult:
    """Aggregated outcome of a single `session/prompt` turn."""

    text: str
    stop_reason: str = "end_turn"
    usage: dict[str, int] = field(default_factory=dict)
    tool_calls: list[dict[str, Any]] = field(default_factory=list)
    updates: list[dict[str, Any]] = field(default_factory=list)


def _split_model_and_effort(model_id: str) -> tuple[str, str | None]:
    for suffix in ("-xhigh", "-high", "-medium", "-low"):
        if model_id.endswith(suffix):
            return model_id[: -len(suffix)], suffix[1:]
    return model_id, None


def _extract_session_model_id(result: dict[str, Any]) -> str:
    """Return the active model ID reported by `session/new` or `session/resume`, if present."""
    models = result.get("models")
    if isinstance(models, dict):
        cur = str(models.get("currentModelId") or models.get("current_model_id") or "").strip()
        if cur:
            return cur
    config_options = result.get("configOptions")
    if isinstance(config_options, list):
        for opt in config_options:
            if isinstance(opt, dict) and str(opt.get("id") or "").strip() == "model":
                val = str(opt.get("currentValue") or opt.get("value") or "").strip()
                if val:
                    return val
    return ""


def _cap_timeout(cap: float | None, rem: float | None) -> float | None:
    vals = [float(v) for v in (cap, rem) if v is not None]
    return max(0.5, min(vals)) if vals else None


def _extract_cli_log_file_arg(args: Sequence[str]) -> Path | None:
    """Return the path configured by `--cli_log_file` or `--log-file` in `args`, if any."""
    it = iter(args)
    for tok in it:
        flag, sep, val = tok.partition("=")
        if flag in ("--cli_log_file", "--log-file"):
            raw = (val if sep else next(it, "")).strip()
            return Path(raw) if raw else None
    return None


def _is_active_acp_log_line(line: str) -> bool:
    """Return True iff an `agy acp` log line proves real inference or cascade execution."""
    return any(marker in line for marker in _ACTIVE_ACP_LOG_MARKERS)


class _AcpLogProgressTracker:
    """Incrementally tails an `agy acp` log file from the start of a single turn."""

    def __init__(self, path: Path) -> None:
        self._path = Path(path)
        self._inode: int | None = None
        self._offset = 0
        self._partial = b""
        with contextlib.suppress(OSError):
            st = os.stat(self._path)
            self._inode = st.st_ino
            self._offset = st.st_size

    def has_progress(self) -> bool:
        try:
            st = os.stat(self._path)
        except OSError:
            return False
        if self._inode == st.st_ino and st.st_size == self._offset:
            return False
        found = False
        try:
            with open(self._path, "rb") as fh:
                fst = os.fstat(fh.fileno())
                if self._inode != fst.st_ino or fst.st_size < self._offset:
                    self._inode = fst.st_ino
                    self._offset = 0
                    self._partial = b""
                remaining = fst.st_size - self._offset
                if remaining <= 0:
                    return False
                fh.seek(self._offset)
                while remaining > 0:
                    chunk = fh.read(min(_LOG_PROGRESS_READ_CHUNK_BYTES, remaining))
                    if not chunk:
                        break
                    self._offset += len(chunk)
                    remaining -= len(chunk)
                    lines = (self._partial + chunk).split(b"\n")
                    self._partial = lines.pop()[-_LOG_PROGRESS_PARTIAL_MAX_CHARS:]
                    if not found and any(m in line for line in lines for m in _ACTIVE_ACP_LOG_MARKERS_BYTES):
                        found = True
        except OSError:
            return False
        return found


def _collect_descendants(
    children_by_ppid: dict[int, list[tuple[int, str, str]]],
    root_pid: int,
) -> tuple[tuple[int, str], ...]:
    descendants: list[tuple[int, str]] = []
    visited: set[int] = {root_pid}
    queue: deque[int] = deque([root_pid])
    while queue:
        cur = queue.popleft()
        for child_pid, stat, cputime in children_by_ppid.get(cur, ()):
            if child_pid in visited:
                continue
            visited.add(child_pid)
            queue.append(child_pid)
            if not stat.startswith(("Z", "X")):
                descendants.append((child_pid, cputime))
    descendants.sort()
    return tuple(descendants)


def _parse_ps_descendants(ps_output: str, root_pid: int) -> tuple[tuple[int, str], ...]:
    """Parse `ps -axo pid=,ppid=,stat=,time=` into sorted `(pid, cputime)` for non-zombie descendants."""
    if root_pid <= 0:
        return ()
    children_by_ppid: dict[int, list[tuple[int, str, str]]] = {}
    for raw_line in ps_output.splitlines():
        parts = raw_line.split(None, 3)
        if len(parts) < 4:
            continue
        try:
            pid = int(parts[0])
            ppid = int(parts[1])
        except ValueError:
            continue
        children_by_ppid.setdefault(ppid, []).append((pid, parts[2], parts[3].strip()))
    return _collect_descendants(children_by_ppid, root_pid)


def _parse_proc_stat_entry(raw: str) -> tuple[int, int, str, str] | None:
    """Parse one Linux `/proc/<pid>/stat` line into `(pid, ppid, state, cpu_ticks)`."""
    lparen = raw.find("(")
    rparen = raw.rfind(")")
    if lparen <= 0 or rparen <= lparen:
        return None
    fields = raw[rparen + 1 :].split()
    if len(fields) < 13:
        return None
    try:
        pid = int(raw[:lparen].strip())
        state = fields[0]
        ppid = int(fields[1])
        cpu_ticks = int(fields[11]) + int(fields[12])
    except ValueError:
        return None
    return (pid, ppid, state, str(cpu_ticks))


def _snapshot_proc_descendants(
    root_pid: int,
    proc_root: Path = Path("/proc"),
) -> tuple[tuple[int, str], ...] | None:
    """Read Linux `/proc/<pid>/stat` for clock-tick (sub-second) descendant CPU accounting."""
    if root_pid <= 0:
        return ()
    children_by_ppid: dict[int, list[tuple[int, str, str]]] = {}
    try:
        with os.scandir(proc_root) as entries:
            for entry in entries:
                if not entry.name.isdigit():
                    continue
                try:
                    with open(os.path.join(entry.path, "stat"), "r", encoding="ascii", errors="replace") as fh:
                        parsed = _parse_proc_stat_entry(fh.read())
                except OSError:
                    continue
                if parsed is not None:
                    pid, ppid, state, cpu_ticks = parsed
                    children_by_ppid.setdefault(ppid, []).append((pid, state, cpu_ticks))
    except OSError:
        return None
    return _collect_descendants(children_by_ppid, root_pid)


def _snapshot_descendant_processes(root_pid: int) -> tuple[tuple[int, str], ...] | None:
    """Return sorted `(pid, cputime)` of non-zombie descendants, or `None` on probe failure."""
    if root_pid <= 0:
        return ()
    if sys.platform.startswith("linux"):
        return _snapshot_proc_descendants(root_pid)
    try:
        res = subprocess.run(
            ["ps", "-axo", "pid=,ppid=,stat=,time="],
            capture_output=True,
            text=True,
            timeout=2.0,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if res.returncode != 0:
        return None
    return _parse_ps_descendants(res.stdout, root_pid)


def _signal_detached_pids(pids: Sequence[int], sig: int) -> list[int]:
    """Signal detached descendant PIDs (or probe liveness when `sig == 0`); return still-alive PIDs."""
    alive: list[int] = []
    for pid in pids:
        with contextlib.suppress(ProcessLookupError, PermissionError, OSError):
            if sig != 0 and os.getpgid(pid) == pid:
                os.killpg(pid, sig)
            else:
                os.kill(pid, sig)
            alive.append(pid)
    return alive


def call_with_optional_stop(
    fn: Callable[..., _T],
    *args: Any,
    stop: threading.Event | None = None,
    **kwargs: Any,
) -> _T:
    """Invoke `fn(*args, **kwargs)`, forwarding `stop` only when `fn` accepts it."""
    if stop is not None:
        target = fn.side_effect if callable(getattr(fn, "side_effect", None)) else fn
        try:
            params = inspect.signature(target).parameters
        except (TypeError, ValueError):
            params = {}
        if "stop" in params or any(p.kind is inspect.Parameter.VAR_KEYWORD for p in params.values()):
            kwargs["stop"] = stop
    return fn(*args, **kwargs)


def is_model_catalog_error(exc: Exception) -> bool:
    """Return True when an ACP RPC error indicates `agy`'s model catalog failed to load."""
    if not isinstance(exc, AcpRpcError):
        return False
    msg = str(exc.rpc_message or "").lower()
    return any(tok in msg for tok in _MODEL_CATALOG_ERROR_TOKENS)


def _is_transient_set_model_error(exc: AcpRpcError) -> bool:
    """Return True when `session/set_model` likely failed due to cold-start model-catalog cache miss/EOF."""
    if exc.code in (-32602, -32603):
        return True
    msg = str(exc.rpc_message or "").lower()
    return any(tok in msg for tok in _TRANSIENT_RPC_TOKENS)


def is_transient_acp_error(exc: Exception) -> bool:
    """Return True when an ACP failure is likely transient (network/proxy EOF or cold-start blip).

    Note: `agy acp` emits `-32000: Authentication required` when cold-start keyring token
    validation hits a transient `oauth2.googleapis.com/token: EOF` network error, so generic
    `-32000` remains retryable (resetting the poisoned ACP process between attempts) while
    explicit permanent markers (`not logged in`, `quota`, etc.), user cancellations, and
    caller slot-acquisition timeouts fail immediately.
    """
    if isinstance(exc, AcpTimeoutError):
        return exc.reason not in ("cancelled", "acquire_timeout", "completion_grace")
    if isinstance(exc, (FileNotFoundError, IsADirectoryError, NotADirectoryError, PermissionError)):
        return False
    msg = str(exc or "").lower()
    if any(tok in msg for tok in _PERMANENT_ACP_MARKERS):
        return False
    if isinstance(exc, (TimeoutError, AcpProcessExitedError, OSError)):
        return True
    if isinstance(exc, AcpRpcError):
        if exc.code in (-32602, -32603, -32000):
            return True
        return any(tok in msg for tok in _TRANSIENT_RPC_TOKENS)
    return False


def is_transient_resume_error(exc: Exception) -> bool:
    """Return True when `session/resume` failed due to a process/network/cold-start fault.

    Treats transport/process/timeout failures, cold-start `-32000` auth EOFs, and RPC
    messages matching `_TRANSIENT_RPC_TOKENS` as transient (retry and preserve session ID).
    Generic `-32603` storage/read/load failures without transient markers return False so
    the caller falls back to `session/new` immediately; if the ACP server itself is down,
    `session/new` also fails and is retried by the outer cold-start loop without dropping
    the persisted session ID.
    """
    if not is_transient_acp_error(exc):
        return False
    if isinstance(exc, (TimeoutError, AcpTimeoutError, AcpProcessExitedError, OSError)):
        return True
    if isinstance(exc, AcpRpcError):
        msg = str(exc.rpc_message or "").lower()
        if any(tok in msg for tok in _MISSING_SESSION_TOKENS):
            return False
        if exc.code == -32000:
            return True
        return any(tok in msg for tok in _TRANSIENT_RPC_TOKENS)
    return False


def retry_acp_cold_start(
    attempt_fn: Callable[[float | None], _T],
    *,
    retries: int | None = None,
    backoffs: Sequence[float] | None = None,
    stop: threading.Event | None = None,
    deadline: float | None = None,
    label: str = "",
    on_retry: Callable[[int, int, float, Exception], None] | None = None,
) -> _T:
    """Run an idempotent pre-prompt ACP cold-start step, retrying transient boot failures.

    Callers MUST only wrap pre-prompt setup (`start`, `resume_session`/`new_session`, `set_model`)
    and close any poisoned `AgyAcpClient` before returning or inside `on_retry`. Never wrap
    `session/prompt` or side-effecting tool execution.
    """
    max_retries = max(0, int(DEFAULT_COLD_START_RETRIES if retries is None else retries))
    raw_backoffs = DEFAULT_COLD_START_BACKOFFS if backoffs is None else backoffs
    backoff_seq = tuple(float(b) for b in raw_backoffs) or DEFAULT_COLD_START_BACKOFFS
    total_attempts = max_retries + 1
    for attempt in range(total_attempts):
        if stop is not None and stop.is_set():
            raise AcpTimeoutError("ACP cold-start cancelled", reason="cancelled")
        rem = (deadline - time.monotonic()) if deadline is not None else None
        if rem is not None and rem <= 0.0:
            raise AcpTimeoutError("ACP cold-start budget exhausted", reason="total_timeout")
        try:
            return attempt_fn(rem)
        except Exception as exc:
            if (
                attempt >= max_retries
                or (stop is not None and stop.is_set())
                or not is_transient_acp_error(exc)
            ):
                raise
            backoff = backoff_seq[min(attempt, len(backoff_seq) - 1)]
            if deadline is not None:
                rem_after = deadline - time.monotonic()
                if rem_after <= 0.25:
                    raise
                backoff = min(backoff, max(0.0, rem_after - 0.25))
            if label:
                _log.warning(
                    "%s cold-start transient failure (attempt %d/%d); retrying in %.1fs: %s",
                    label,
                    attempt + 1,
                    total_attempts,
                    backoff,
                    exc,
                )
            if on_retry is not None:
                on_retry(attempt + 1, total_attempts, backoff, exc)
            if backoff > 0.0:
                if stop is not None:
                    if stop.wait(timeout=backoff):
                        raise AcpTimeoutError("ACP cold-start cancelled", reason="cancelled")
                else:
                    time.sleep(backoff)
    raise AssertionError("unreachable")  # pragma: no cover


def open_acp_session_with_retry(
    client_factory: Callable[[], AgyAcpClient],
    *,
    cwd: Path,
    system_prompt_append: str = "",
    model: str = "",
    mcp_servers: Sequence[dict[str, Any]] = (),
    init_timeout: float | None = None,
    session_timeout: float | None = None,
    retries: int | None = None,
    backoffs: Sequence[float] | None = None,
    stop: threading.Event | None = None,
    deadline: float | None = None,
    label: str = "",
    on_retry: Callable[[int, int, float, Exception], None] | None = None,
) -> tuple[AgyAcpClient, str]:
    """Spawn a fresh `AgyAcpClient` and open a session, closing & replacing poisoned cold starts."""

    def _attempt(rem: float | None) -> tuple[AgyAcpClient, str]:
        candidate = client_factory()
        try:
            start_kwargs: dict[str, Any] = {}
            eff_init = _cap_timeout(init_timeout, rem)
            if eff_init is not None:
                start_kwargs["init_timeout"] = eff_init
            call_with_optional_stop(candidate.start, stop=stop, **start_kwargs)

            sess_rem = (deadline - time.monotonic()) if deadline is not None else None
            if sess_rem is not None and sess_rem <= 0.0:
                raise AcpTimeoutError("ACP cold-start budget exhausted before session/new", reason="total_timeout")

            new_kwargs: dict[str, Any] = {
                "cwd": cwd,
                "system_prompt_append": system_prompt_append,
                "model": model,
                "mcp_servers": mcp_servers,
            }
            eff_sess = _cap_timeout(session_timeout, sess_rem)
            if eff_sess is not None:
                new_kwargs["timeout"] = eff_sess
            sid = call_with_optional_stop(candidate.new_session, stop=stop, **new_kwargs)
            return candidate, sid
        except Exception:
            with contextlib.suppress(Exception):
                candidate.close()
            raise

    return retry_acp_cold_start(
        _attempt,
        retries=retries,
        backoffs=backoffs,
        stop=stop,
        deadline=deadline,
        label=label,
        on_retry=on_retry,
    )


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
        dangerously_skip_permissions: bool = True,
        cli_log_file: Path | str | None = None,
        on_stderr_line: Callable[[str], None] | None = None,
    ) -> None:
        self._binary = binary
        self._cwd = Path(cwd) if cwd is not None else Path.cwd()
        self._env = dict(env) if env is not None else None
        self._extra_args = tuple(extra_args)
        self._cmd_override = tuple(cmd_override) if cmd_override is not None else None
        self._cli_dir_name = cli_dir_name
        self._add_dirs = tuple(Path(d) for d in add_dirs)
        self._dangerously_skip_permissions = bool(dangerously_skip_permissions)
        self._explicit_cli_log_file = Path(cli_log_file) if cli_log_file is not None else None
        self._active_log_file: Path | None = None
        self._owns_log_file = False
        self._on_stderr_line = on_stderr_line
        self._proc: subprocess.Popen[str] | None = None
        self._req_counter = itertools.count(1)
        self._lifecycle_lock = threading.RLock()
        self._write_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._pending: dict[Any, tuple[threading.Event, dict[str, Any], subprocess.Popen[str] | None]] = {}
        self._session_policies: dict[str, PermissionPolicy] = {}
        self._session_update_hooks: dict[str, Callable[[dict[str, Any]], None]] = {}
        self._session_activity_ts: dict[str, float] = {}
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
        cmd = [
            cli,
            "acp",
            "--stdio",
            "--disable-telemetry",
            "--include-default-customizations=false",
        ]
        if self._dangerously_skip_permissions:
            cmd.append("--dangerously-skip-permissions")
        if self._cli_dir_name:
            ensure_isolated_agy_cli_dir(self._cli_dir_name)
            cmd.extend(["--cli_dir_name", self._cli_dir_name])
        for extra_dir in self._add_dirs:
            resolved = Path(extra_dir).expanduser().resolve()
            if resolved.exists():
                cmd.extend(["--add-dir", str(resolved)])
        log_path = self._active_log_file or self._explicit_cli_log_file
        if log_path is not None and _extract_cli_log_file_arg(self._extra_args) is None:
            cmd.extend(["--cli_log_file", str(log_path)])
        cmd.extend(self._extra_args)
        return cmd

    def _prepare_log_file(self) -> None:
        if self._cmd_override is not None:
            self._active_log_file = self._explicit_cli_log_file or _extract_cli_log_file_arg(self._cmd_override)
            self._owns_log_file = False
            return
        configured = _extract_cli_log_file_arg(self._extra_args) or self._explicit_cli_log_file
        if configured is not None:
            self._active_log_file = configured
            self._owns_log_file = False
            return
        fd, tmp_log = tempfile.mkstemp(prefix="momo-agy-acp-", suffix=".log")
        os.close(fd)
        with contextlib.suppress(OSError):
            os.chmod(tmp_log, 0o600)
        self._active_log_file = Path(tmp_log)
        self._owns_log_file = True

    def start(
        self,
        *,
        init_timeout: float = 30.0,
        stop: threading.Event | None = None,
    ) -> dict[str, Any]:
        """Spawn the ACP process (if not running) and complete the v1 `initialize` handshake."""
        with self._lifecycle_lock:
            if self.alive and self._initialized:
                return self._agent_capabilities
            if stop is not None and stop.is_set():
                raise AcpTimeoutError("ACP initialize cancelled", reason="cancelled")
            self.close()
            self._closed = False
            self._cwd.mkdir(parents=True, exist_ok=True)
            try:
                self._prepare_log_file()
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
                result = self._rpc(
                    "initialize",
                    {
                        "protocolVersion": 1,
                        "clientCapabilities": {},
                        "clientInfo": {"name": "MoMoAgent", "version": "1.0.0"},
                    },
                    timeout=init_timeout,
                    stop=stop,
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
                    continue
                if not isinstance(msg, dict):
                    continue
                if self._proc is not proc:
                    break
                self._dispatch_incoming(msg)
        finally:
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

        if has_method and has_id:
            self._handle_server_request(msg)
            return

        if has_id and ("result" in msg or "error" in msg):
            rid = msg["id"]
            with self._state_lock:
                entry = self._pending.pop(rid, None)
            if entry is not None:
                ev, box, _ = entry
                box["response"] = msg
                ev.set()
            return

        if has_method:
            params = msg.get("params") if isinstance(msg.get("params"), dict) else {}
            sid = str(params.get("sessionId") or "")
            with self._state_lock:
                if sid and sid in self._session_activity_ts:
                    self._session_activity_ts[sid] = time.monotonic()
                hook = self._session_update_hooks.get(sid)
            if hook is not None:
                with contextlib.suppress(Exception):
                    hook(msg)

    def _handle_server_request(self, msg: dict[str, Any]) -> None:
        req_id = msg["id"]
        method = str(msg.get("method") or "")
        params = msg.get("params") if isinstance(msg.get("params"), dict) else {}
        sid = str(params.get("sessionId") or "")
        if sid:
            with self._state_lock:
                if sid in self._session_activity_ts:
                    self._session_activity_ts[sid] = time.monotonic()

        if method == "session/request_permission":
            tool_call = params.get("toolCall") if isinstance(params.get("toolCall"), dict) else {}
            options = params.get("options") if isinstance(params.get("options"), list) else []
            with self._state_lock:
                policy = self._session_policies.get(sid) or AllowAllPolicy()
            try:
                decision = policy.evaluate(tool_call, options)
            except Exception as exc:
                decision = PermissionDecision(
                    allow=False,
                    reason=f"Permission policy evaluation failed: {exc}",
                    option_id=_pick_option_id(options, allow=False),
                )
            rpc_result = _decision_to_rpc_result(decision, options)
            with contextlib.suppress(AcpError):
                self._send_frame({"jsonrpc": "2.0", "id": req_id, "result": rpc_result})
            return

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
        timeout: float | None = 45.0,
        idle_timeout: float | None = None,
        max_silent_timeout: float | None = None,
        activity_session_id: str | None = None,
        stop: threading.Event | None = None,
        cancel_session_id: str | None = None,
        owner_proc: subprocess.Popen[str] | None = None,
        completion_submitted_at: Callable[[], float | None] | None = None,
        completion_grace_timeout: float | None = None,
    ) -> dict[str, Any]:
        proc = owner_proc or self._proc
        idle_limit = float(idle_timeout) if idle_timeout is not None else None
        grace_limit = (
            max(0.0, float(completion_grace_timeout))
            if completion_submitted_at is not None and completion_grace_timeout is not None
            else None
        )
        log_tracker = (
            _AcpLogProgressTracker(self._active_log_file)
            if idle_limit is not None and self._active_log_file is not None
            else None
        )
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

        def _raise_timeout(message: str, *, reason: str) -> NoReturn:
            with self._state_lock:
                self._pending.pop(rid, None)
            if cancel_session_id:
                with contextlib.suppress(Exception):
                    self.cancel(cancel_session_id)
            raise AcpTimeoutError(message, reason=reason)

        start_mono = time.monotonic()
        hard_deadline = (start_mono + float(timeout)) if timeout is not None else None
        silent_cap = (
            max(idle_limit, float(max_silent_timeout))
            if max_silent_timeout is not None
            else idle_limit * DEFAULT_MAX_SILENT_MULTIPLIER
        ) if idle_limit is not None else None
        probe_interval = (
            max(0.05, min(DEFAULT_LIVENESS_POLL_INTERVAL, idle_limit / 4.0))
            if idle_limit is not None
            else None
        )
        prev_child_snapshot: tuple[tuple[int, str], ...] | None = None
        last_probe_ts = start_mono
        last_probe_activity_ts = start_mono
        last_probe_source = ""
        cancel_deadline: float | None = None
        cancel_sent = False

        def _probe_external_liveness() -> None:
            nonlocal last_probe_ts, last_probe_activity_ts, last_probe_source, prev_child_snapshot
            progressed_source = "acp_log" if (log_tracker is not None and log_tracker.has_progress()) else ""
            if proc is not None and proc.poll() is None:
                snap = _snapshot_descendant_processes(proc.pid)
                if snap is not None:
                    if prev_child_snapshot is not None and snap and snap != prev_child_snapshot:
                        progressed_source = progressed_source or "child_process"
                    prev_child_snapshot = snap
            probe_done = time.monotonic()
            last_probe_ts = probe_done
            if progressed_source:
                last_probe_activity_ts = probe_done
                last_probe_source = progressed_source

        while True:
            if ev.is_set():
                break
            now = time.monotonic()
            if cancel_sent:
                assert cancel_deadline is not None
                remaining = cancel_deadline - now
                if remaining <= 0:
                    with self._state_lock:
                        self._pending.pop(rid, None)
                    raise AcpTimeoutError(f"ACP {method} cancelled", reason="cancelled")
                if ev.wait(timeout=remaining):
                    break
                continue
            if stop is not None and stop.is_set():
                cancel_sent = True
                if cancel_session_id:
                    with contextlib.suppress(Exception):
                        self.cancel(cancel_session_id)
                    cancel_deadline = min(now + 5.0, hard_deadline) if hard_deadline is not None else now + 5.0
                    if cancel_deadline > now:
                        continue
                with self._state_lock:
                    self._pending.pop(rid, None)
                raise AcpTimeoutError(f"ACP {method} cancelled", reason="cancelled")

            hard_remaining = (hard_deadline - now) if hard_deadline is not None else None
            if hard_remaining is not None and hard_remaining <= 0:
                _raise_timeout(f"ACP {method} timed out after {float(timeout):.1f}s", reason="total_timeout")

            wait_bounds: list[float] = [hard_remaining] if hard_remaining is not None else []
            submitted_at = (
                completion_submitted_at()
                if grace_limit is not None and completion_submitted_at is not None
                else None
            )
            last_stdout_ts = start_mono
            if idle_limit is not None or submitted_at is not None:
                with self._state_lock:
                    last_stdout_ts = self._session_activity_ts.get(activity_session_id or "", start_mono)

            grace_deadline: float | None = None
            if submitted_at is not None and grace_limit is not None:
                grace_deadline = min(
                    max(last_stdout_ts, submitted_at) + grace_limit,
                    submitted_at + grace_limit * DEFAULT_POST_COMPLETE_MAX_MULTIPLIER,
                )
                grace_remaining = grace_deadline - now
                if grace_remaining <= 0:
                    _log.info(
                        "ACP %s completion_grace elapsed after %.1fs (since_submit=%.1fs, stdout_silent=%.1fs); cancelling lingering work",
                        method,
                        grace_limit,
                        max(0.0, now - submitted_at),
                        max(0.0, now - last_stdout_ts),
                    )
                    _raise_timeout(
                        f"ACP {method} did not finish within {grace_limit:.1f}s after task completion",
                        reason="completion_grace",
                    )
                wait_bounds.append(grace_remaining)

            if idle_limit is not None:
                assert silent_cap is not None and probe_interval is not None
                if last_stdout_ts > last_probe_ts:
                    prev_child_snapshot = None
                silent_remaining = (last_stdout_ts + silent_cap) - now
                if silent_remaining <= 0:
                    _log.warning(
                        "ACP %s max_silent_timeout after %.1fs without session output (last_signal=%s)",
                        method,
                        silent_cap,
                        last_probe_source or "none",
                    )
                    _raise_timeout(
                        f"ACP {method} exceeded max silent duration ({silent_cap:.1f}s) without session output",
                        reason="idle_timeout",
                    )
                idle_deadline = max(last_stdout_ts, last_probe_activity_ts) + idle_limit
                next_probe_at = max(last_stdout_ts, last_probe_ts) + probe_interval
                should_probe = grace_deadline is None or idle_deadline < grace_deadline
                if should_probe and (
                    now >= next_probe_at or (now >= idle_deadline and last_probe_ts < idle_deadline)
                ):
                    _probe_external_liveness()
                    continue
                idle_remaining = idle_deadline - now
                if idle_remaining <= 0:
                    _log.warning(
                        "ACP %s idle_timeout after %.1fs (stdout_silent=%.1fs, last_signal=%s)",
                        method,
                        idle_limit,
                        max(0.0, now - last_stdout_ts),
                        last_probe_source or "stdout",
                    )
                    _raise_timeout(
                        f"ACP {method} stalled with no activity for {idle_limit:.1f}s",
                        reason="idle_timeout",
                    )
                wait_bounds.extend((idle_remaining, silent_remaining))
                if should_probe:
                    wait_bounds.append(next_probe_at - now)

            min_rem = min(wait_bounds) if wait_bounds else None
            poll_cap = 0.2 if stop is not None else None
            if grace_limit is not None:
                grace_poll = max(0.02, min(0.2, grace_limit / 4.0))
                poll_cap = min(poll_cap, grace_poll) if poll_cap is not None else grace_poll
            wait_step = (min(min_rem, poll_cap) if min_rem is not None else poll_cap) if poll_cap is not None else min_rem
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
        """Run official ACP JSON-RPC `authenticate` (loopback OAuth callback & browser flow)."""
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
        stop: threading.Event | None = None,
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
        result = self._rpc("session/new", params, timeout=timeout, stop=stop)
        sid = str(result.get("sessionId") or "").strip()
        if not sid:
            raise AcpError("ACP session/new returned empty sessionId")
        current_model = _extract_session_model_id(result)
        if model.strip() and current_model != model.strip():
            rem = deadline - time.monotonic()
            if rem <= 0.0:
                raise AcpTimeoutError(f"ACP session/new budget exhausted before set_model ({timeout:.1f}s)")
            # Keep in-process retries brief (1x 0.4s); poisoned `loadCodeAssist: EOF` processes
            # negatively cache failures and recover via outer process-reset cold-start retry.
            self.set_model(sid, model.strip(), timeout=min(15.0, rem), retries=1, retry_delay=0.4, stop=stop)
        if mode.strip():
            rem = deadline - time.monotonic()
            if rem <= 0.0:
                raise AcpTimeoutError(f"ACP session/new budget exhausted before set_config_option ({timeout:.1f}s)")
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
        stop: threading.Event | None = None,
    ) -> dict[str, Any]:
        """Resume an existing ACP session, falling back to `session/load` if needed."""
        if not self.alive or not self._initialized:
            self.start()
        params = {
            "sessionId": session_id,
            "cwd": str((cwd or self._cwd).resolve()),
            "mcpServers": list(mcp_servers),
        }
        deadline = time.monotonic() + float(timeout)
        try:
            return self._rpc("session/resume", params, timeout=timeout, stop=stop)
        except AcpRpcError as exc:
            msg = str(exc.rpc_message or "").lower()
            if exc.code == -32601 or (exc.code == -32603 and "session/load" in msg):
                rem = deadline - time.monotonic()
                if rem <= 0.0:
                    raise AcpTimeoutError(
                        f"ACP resume_session budget exhausted before session/load ({timeout:.1f}s)",
                        reason="total_timeout",
                    ) from exc
                return self._rpc("session/load", params, timeout=rem, stop=stop)
            raise

    def set_model(
        self,
        session_id: str,
        model_id: str,
        *,
        timeout: float = 15.0,
        retries: int = 2,
        retry_delay: float = 0.6,
        stop: threading.Event | None = None,
    ) -> None:
        """Switch session model via `session/set_model`.

        - Retries transient cold-start catalog errors (e.g. `-32602` when `availableModels`
          failed `loadCodeAssist: EOF`) using the exact full `model_id` without mangling it.
        - Falls back to `session/set_config_option` strictly when the server returns `-32601`
          (legacy ACP server without `session/set_model`).
        """
        deadline = time.monotonic() + float(timeout)
        max_attempts = max(1, int(retries) + 1)
        for attempt in range(max_attempts):
            rem = deadline - time.monotonic()
            if rem <= 0.0:
                raise AcpTimeoutError(f"ACP set_model timed out ({timeout:.1f}s)")
            try:
                self._rpc(
                    "session/set_model",
                    {"sessionId": session_id, "modelId": model_id},
                    timeout=rem,
                    stop=stop,
                )
                return
            except AcpRpcError as exc:
                if exc.code == -32601:
                    base, effort = _split_model_and_effort(model_id)
                    rem_fb = deadline - time.monotonic()
                    if rem_fb <= 0.0:
                        raise AcpTimeoutError(f"ACP set_model fallback timed out ({timeout:.1f}s)")
                    self.set_config_option(session_id, "model", base, timeout=rem_fb)
                    if effort:
                        rem2 = deadline - time.monotonic()
                        if rem2 <= 0.0:
                            raise AcpTimeoutError(f"ACP set_model thought_level timed out ({timeout:.1f}s)")
                        with contextlib.suppress(AcpRpcError):
                            self.set_config_option(session_id, "thought_level", effort, timeout=rem2)
                    return
                if attempt + 1 < max_attempts and _is_transient_set_model_error(exc):
                    sleep_for = min(float(retry_delay) * (attempt + 1), max(0.0, deadline - time.monotonic() - 0.25))
                    if sleep_for > 0.0:
                        if stop is not None:
                            if stop.wait(timeout=sleep_for):
                                raise AcpTimeoutError("ACP set_model cancelled", reason="cancelled")
                        else:
                            time.sleep(sleep_for)
                        continue
                raise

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
        timeout: float | None = 180.0,
        idle_timeout: float | None = None,
        max_silent_timeout: float | None = None,
        stop: threading.Event | None = None,
        on_update: Callable[[dict[str, Any]], None] | None = None,
        completion_submitted_at: Callable[[], float | None] | None = None,
        completion_grace_timeout: float | None = None,
    ) -> AcpTurnResult:
        """Execute one `session/prompt` turn.

        When `timeout` is `None`, no hard wall-clock ceiling is enforced; pair with
        `idle_timeout` to abort when neither ACP session frames nor underlying
        execution probes (`--cli_log_file` inference markers / active child
        process progress) advance within `idle_timeout`, bounded by
        `max_silent_timeout` during continuous stdout silence.
        """
        if isinstance(content, str):
            blocks: list[dict[str, Any]] = [{"type": "text", "text": content}]
        else:
            blocks = list(content)

        chunks: list[str] = []
        tool_calls: list[dict[str, Any]] = []
        updates: list[dict[str, Any]] = []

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

        active_policy = policy or AllowAllPolicy()
        with self._state_lock:
            self._session_policies[session_id] = active_policy
            self._session_update_hooks[session_id] = _handle_update
            self._session_activity_ts[session_id] = time.monotonic()
        track_activity = idle_timeout is not None or (
            completion_submitted_at is not None and completion_grace_timeout is not None
        )
        try:
            result = self._rpc(
                "session/prompt",
                {"sessionId": session_id, "prompt": blocks},
                timeout=timeout,
                idle_timeout=idle_timeout,
                max_silent_timeout=max_silent_timeout,
                activity_session_id=session_id if track_activity else None,
                stop=stop,
                cancel_session_id=session_id,
                completion_submitted_at=completion_submitted_at,
                completion_grace_timeout=completion_grace_timeout,
            )
        finally:
            with self._state_lock:
                self._session_update_hooks.pop(session_id, None)
                self._session_policies.pop(session_id, None)
                self._session_activity_ts.pop(session_id, None)

        raw_usage = result.get("usage") if isinstance(result.get("usage"), dict) else {}
        usage = {str(k): int(v) for k, v in raw_usage.items() if isinstance(v, (int, float))}
        return AcpTurnResult(
            text="".join(chunks).strip(),
            stop_reason=str(result.get("stopReason") or "end_turn"),
            usage=usage,
            tool_calls=tool_calls,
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
        """Terminate and reap the ACP subprocess group and owned temp log file."""
        with self._lifecycle_lock:
            self._closed = True
            self._initialized = False
            proc = self._proc
            self._proc = None
            log_to_unlink = self._active_log_file if self._owns_log_file else None
            self._active_log_file = None
            self._owns_log_file = False
        if proc is not None:
            with contextlib.suppress(Exception):
                if proc.stdin and not proc.stdin.closed:
                    proc.stdin.close()
            if proc.poll() is None:
                detached: list[int] = []
                for pid, _ in _snapshot_descendant_processes(proc.pid) or ():
                    with contextlib.suppress(OSError):
                        if os.getpgid(pid) != proc.pid:
                            detached.append(pid)
                with contextlib.suppress(ProcessLookupError, OSError):
                    os.killpg(proc.pid, signal.SIGTERM)
                detached = _signal_detached_pids(detached, signal.SIGTERM)
                try:
                    proc.wait(timeout=2.0)
                except subprocess.TimeoutExpired:
                    with contextlib.suppress(ProcessLookupError, OSError):
                        os.killpg(proc.pid, signal.SIGKILL)
                    with contextlib.suppress(Exception):
                        proc.wait(timeout=2.0)
                if detached:
                    grace_end = time.monotonic() + 0.3
                    while detached:
                        detached = _signal_detached_pids(detached, 0)
                        if not detached or time.monotonic() >= grace_end:
                            break
                        time.sleep(0.05)
                    _signal_detached_pids(detached, signal.SIGKILL)
            for stream in (proc.stdout, proc.stderr):
                if stream is not None:
                    with contextlib.suppress(Exception):
                        stream.close()
            self._fail_pending_for_proc(proc, AcpProcessExitedError("ACP client closed"))
        if log_to_unlink is not None:
            with contextlib.suppress(OSError):
                log_to_unlink.unlink()


__all__ = [
    "DEFAULT_AGY_CLI_DIR_NAME",
    "DEFAULT_COLD_START_BACKOFFS",
    "DEFAULT_COLD_START_RETRIES",
    "DREAM_MCP_READ_TOOLS",
    "MOMO_MCP_NETWORK_READ_TOOLS",
    "MOMO_MCP_READONLY_TOOLS",
    "MOMO_MCP_WRITE_TOOLS",
    "AcpError",
    "AcpProcessExitedError",
    "AcpRpcError",
    "AcpTimeoutError",
    "AcpTurnResult",
    "AgyAcpClient",
    "AllowAllPolicy",
    "DenyAllPolicy",
    "ImageGeneratorOnlyPolicy",
    "McpOnlyPolicy",
    "PermissionDecision",
    "PermissionPolicy",
    "_decision_to_rpc_result",
    "_extract_session_model_id",
    "_pick_option_id",
    "call_with_optional_stop",
    "ensure_isolated_agy_cli_dir",
    "is_model_catalog_error",
    "is_transient_acp_error",
    "is_transient_resume_error",
    "open_acp_session_with_retry",
    "retry_acp_cold_start",
]

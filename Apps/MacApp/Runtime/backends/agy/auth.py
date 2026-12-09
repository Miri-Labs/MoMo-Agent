"""Antigravity (`agy`) CLI discovery, Google subscription auth, model catalog, and quota inspection."""
from __future__ import annotations

from collections.abc import Callable
import contextlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import tempfile
import threading
import time
from typing import Any
from urllib.parse import urlsplit

from backends.protocols import AuthStatus, QuotaBucket, QuotaSnapshot
from provider_notice import classify_provider_issue, record_provider_issue

DEFAULT_AGY_MODELS: tuple[str, ...] = (
    "gemini-4-neon-high",
    "gemini-4-neon-medium",
    "gemini-4-carbon-medium",
    "gemini-4-carbon-low",
    "gemini-4-hydrogen-medium",
    "gemini-4-hydrogen-low",
)

_ANSI_ESCAPE_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\x07]*\x07")
_TRUSTED_AUTH_HOSTS = frozenset({
    "accounts.google.com",
    "oauth2.googleapis.com",
    "antigravity.google",
    "cli.antigravity.google",
    "antigravity.google.com",
})


def find_agy_binary(explicit: str | None = None) -> str | None:
    """Locate the official local `agy` CLI binary without probing undocumented services."""
    candidates: list[str] = []
    for raw in (explicit, os.environ.get("MOMO_AGY_BIN")):
        if raw and str(raw).strip():
            candidates.append(str(raw).strip())
    which_hit = shutil.which("agy")
    if which_hit:
        candidates.append(which_hit)
    home = Path.home()
    candidates.extend([
        str(home / ".local/bin/agy"),
        "/opt/homebrew/bin/agy",
        "/usr/local/bin/agy",
    ])
    for candidate in candidates:
        path = Path(candidate).expanduser()
        if path.is_file() and os.access(path, os.X_OK):
            return str(path)
    return None


def parse_agy_models_output(raw_stdout: str) -> list[str]:
    """Parse `agy models` stdout (`<model_id>\\t<Display Name>` or whitespace-aligned columns)."""
    cleaned = _ANSI_ESCAPE_RE.sub("", raw_stdout or "")
    models: list[str] = []
    seen: set[str] = set()
    for raw_line in cleaned.splitlines():
        # Handle carriage-return spinner fragments if captured in a PTY.
        line = raw_line.split("\r")[-1].strip()
        if not line or line.lower().startswith(("fetching ", "available models", "error:")):
            continue
        if "\t" in line:
            model_id = line.split("\t", 1)[0].strip()
        else:
            parts = line.split()
            if not parts:
                continue
            model_id = parts[0].strip()
        if not model_id or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._:-]{1,127}", model_id):
            continue
        if model_id not in seen:
            seen.add(model_id)
            models.append(model_id)
    # Keep Gemini models prioritized first while preserving relative order.
    gemini = [m for m in models if m.lower().startswith("gemini")]
    others = [m for m in models if not m.lower().startswith("gemini")]
    return gemini + others


def parse_agy_usage_json(raw_stdout: str, *, fetched_at: float | None = None) -> tuple[bool, QuotaSnapshot | None, str]:
    """Parse `agy usage --json` output into (connected, QuotaSnapshot, error_text).

    Returns connected=True iff the CLI reports status == 'SUCCESS' with valid JSON envelope.
    """
    text = (raw_stdout or "").strip()
    if not text:
        return False, None, "empty usage output"
    try:
        payload = json.loads(text)
    except json.JSONDecodeError:
        # Tolerate leading/trailing non-JSON lines by locating the outer JSON object.
        start = text.find("{")
        end = text.rfind("}")
        if start == -1 or end <= start:
            return False, None, "unparseable usage output"
        try:
            payload = json.loads(text[start : end + 1])
        except json.JSONDecodeError:
            return False, None, "unparseable usage output"
    if not isinstance(payload, dict):
        return False, None, "invalid usage payload"

    status = str(payload.get("status") or "").strip().upper()
    if status != "SUCCESS":
        err = str(payload.get("error") or payload.get("response") or status or "usage error").strip()
        return False, None, err

    command = payload.get("command") if isinstance(payload.get("command"), dict) else {}
    data = command.get("data") if isinstance(command.get("data"), dict) else {}
    groups = data.get("groups") if isinstance(data.get("groups"), list) else []

    buckets: list[QuotaBucket] = []
    for grp in groups:
        if not isinstance(grp, dict):
            continue
        grp_name = str(grp.get("name") or "").strip()
        raw_buckets = grp.get("buckets") if isinstance(grp.get("buckets"), list) else []
        for b in raw_buckets:
            if not isinstance(b, dict):
                continue
            bid = str(b.get("id") or "").strip()
            bname = str(b.get("name") or bid).strip()
            window = str(b.get("window") or "").strip()
            raw_frac = b.get("remaining_fraction")
            try:
                frac = max(0.0, min(1.0, float(raw_frac)))
            except (TypeError, ValueError):
                continue
            buckets.append(
                QuotaBucket(
                    id=bid or f"{grp_name}:{window}",
                    name=bname,
                    window=window,
                    remaining_fraction=frac,
                    reset_time=str(b.get("reset_time") or "").strip(),
                    description=str(b.get("description") or "").strip(),
                    group=grp_name,
                )
            )

    gemini_buckets = [b for b in buckets if "gemini" in b.id.lower() or "gemini" in b.group.lower()]
    primary = gemini_buckets or buckets
    exhausted = any(b.remaining_fraction <= 0.0001 for b in primary)

    parts: list[str] = []
    for b in primary:
        pct = max(0, min(100, int(round(b.remaining_fraction * 100))))
        win_label = {"5h": "5小时", "weekly": "本周"}.get(b.window.lower(), b.window or b.name)
        parts.append(f"{win_label}剩余 {pct}%")
    summary = " · ".join(parts)

    snapshot = QuotaSnapshot(
        provider="agy",
        buckets=tuple(buckets),
        summary=summary,
        exhausted=exhausted,
        fetched_at=float(fetched_at if fetched_at is not None else time.time()),
    )
    return True, snapshot, ""


def record_quota_notice_if_exhausted(data_dir: Path, quota: QuotaSnapshot | None) -> dict[str, Any] | None:
    """Map an exhausted AGY quota snapshot into MoMo's app-owned provider_notice."""
    if quota is None or not quota.exhausted:
        return None
    return record_provider_issue(
        Path(data_dir),
        "insufficient_quota: Antigravity subscription usage limit reached",
        provider="agy",
    )


def _stop_login_child(child: subprocess.Popen[Any]) -> None:
    if child.poll() is not None:
        return
    with contextlib.suppress(ProcessLookupError):
        os.killpg(child.pid, signal.SIGTERM)
    try:
        child.wait(timeout=1)
    except subprocess.TimeoutExpired:
        with contextlib.suppress(ProcessLookupError):
            os.killpg(child.pid, signal.SIGKILL)
        child.wait()


class AgyAuthProvider:
    """Official `agy` CLI / Google subscription AuthProvider (zero Gemini API Key)."""

    provider_id = "agy"
    config_provider = "agy"

    def __init__(self, *, binary: str | None = None) -> None:
        self._explicit_binary = binary

    def binary(self) -> str | None:
        return find_agy_binary(self._explicit_binary)

    def _run_cli(self, args: list[str], *, timeout: float = 20.0) -> subprocess.CompletedProcess[str]:
        cli = self.binary()
        if not cli:
            from model_setup import ModelSetupError

            raise ModelSetupError("未检测到 Antigravity CLI (agy)，请先安装后再使用。")
        with tempfile.TemporaryDirectory(prefix="momo-agy-cli-") as tmp:
            return subprocess.run(
                [cli, *args],
                cwd=tmp,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=timeout,
                check=False,
            )

    def catalog(self, credentials: dict[str, Any] | None = None) -> list[str]:
        cli = (credentials or {}).get("binary") or self.binary()
        if not cli:
            return list(DEFAULT_AGY_MODELS)
        try:
            proc = self._run_cli(["models"], timeout=20.0)
        except (OSError, subprocess.SubprocessError):
            return list(DEFAULT_AGY_MODELS)
        parsed = parse_agy_models_output(proc.stdout)
        return parsed if parsed else list(DEFAULT_AGY_MODELS)

    def quota(self) -> QuotaSnapshot | None:
        cli = self.binary()
        if not cli:
            return None
        try:
            proc = self._run_cli(["usage", "--json"], timeout=20.0)
        except (OSError, subprocess.SubprocessError):
            return None
        connected, snapshot, _ = parse_agy_usage_json(proc.stdout)
        return snapshot if connected else None

    def status(self) -> AuthStatus:
        cli = self.binary()
        if not cli:
            return AuthStatus(
                provider=self.provider_id,
                connected=False,
                models=(),
                login_available=False,
                quota=None,
            )
        connected = False
        quota_snap: QuotaSnapshot | None = None
        try:
            proc = self._run_cli(["usage", "--json"], timeout=20.0)
            connected, quota_snap, _ = parse_agy_usage_json(proc.stdout)
        except (OSError, subprocess.SubprocessError):
            connected = False
            quota_snap = None
        models = tuple(self.catalog({"binary": cli})) if connected else DEFAULT_AGY_MODELS
        return AuthStatus(
            provider=self.provider_id,
            connected=connected,
            models=models,
            login_available=True,
            quota=quota_snap,
        )

    def is_valid_auth_url(self, value: str) -> bool:
        try:
            url = urlsplit(value)
        except ValueError:
            return False
        if url.scheme != "https" or url.username or url.password or url.port not in {None, 443}:
            return False
        host = (url.hostname or "").lower()
        if host in _TRUSTED_AUTH_HOSTS:
            return True
        if host.endswith(".google.com") and url.path.startswith(("/o/oauth2", "/auth", "/login")):
            return True
        return False

    def login(
        self,
        authorize: Callable[..., None] = lambda **fields: None,
        flow: str = "device",
    ) -> None:
        from model_setup import ModelSetupError

        cli = self.binary()
        if not cli:
            raise ModelSetupError("请先安装 Antigravity CLI (agy)，再使用 Antigravity 订阅登录。")
        with tempfile.TemporaryDirectory(prefix="momo-agy-login-") as tmp:
            child = subprocess.Popen(
                [cli, "acp", "--login"],
                cwd=tmp,
                stdin=subprocess.DEVNULL,
                start_new_session=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                bufsize=1,
            )

            def report() -> None:
                assert child.stdout is not None
                for line in child.stdout:
                    for url in re.findall(r"https://[^\s\x1b<>\"']+", line):
                        with contextlib.suppress(ValueError):
                            if self.is_valid_auth_url(url):
                                authorize(url=url, expiresAt=time.time() + 300)

            reporter = threading.Thread(target=report, daemon=True)
            reporter.start()
            previous = signal.getsignal(signal.SIGTERM)

            def cancel(signum: int, frame: Any) -> None:
                _stop_login_child(child)
                raise SystemExit(130)

            signal.signal(signal.SIGTERM, cancel)
            try:
                if child.wait(timeout=300) != 0:
                    raise ModelSetupError("Antigravity 登录没有完成，请重试。")
            finally:
                signal.signal(signal.SIGTERM, previous)
                _stop_login_child(child)
                reporter.join(timeout=1)

    def resolve_credentials(self, model: str) -> dict[str, Any]:
        from model_setup import ModelSetupError

        cli = self.binary()
        if not cli:
            raise ModelSetupError("请先安装 Antigravity CLI (agy)。")
        try:
            proc = self._run_cli(["usage", "--json"], timeout=20.0)
        except subprocess.TimeoutExpired as exc:
            raise ModelSetupError("检查 Antigravity 登录状态超时，请稍后重试。") from exc
        except OSError as exc:
            raise ModelSetupError("无法启动 Antigravity CLI，请检查安装状态。") from exc

        connected, quota_snap, err = parse_agy_usage_json(proc.stdout)
        if not connected:
            notice = classify_provider_issue(err or proc.stderr, provider="agy")
            if notice is not None:
                raise ModelSetupError(notice["short_error"])
            raise ModelSetupError("请先登录 Antigravity 订阅账号。")
        if quota_snap is not None and quota_snap.exhausted:
            raise ModelSetupError("Antigravity 当前额度已用完，请稍后重试或切换其他服务。")
        return {
            "provider": "agy",
            "binary": cli,
            "model": model,
            "quota": quota_snap.to_dict() if quota_snap else None,
        }

    def probe(self, model: str, credentials: dict[str, Any]) -> None:
        from model_setup import ModelSetupError
        from .acp_client import AgyAcpClient, DenyAllPolicy

        cli = str(credentials.get("binary") or self.binary() or "").strip()
        if not cli:
            raise ModelSetupError("请先安装 Antigravity CLI (agy)。")
        with tempfile.TemporaryDirectory(prefix="momo-agy-probe-") as tmp:
            client = AgyAcpClient(binary=cli, cwd=Path(tmp))
            try:
                client.start()
                sid = client.new_session(
                    cwd=Path(tmp),
                    model=model,
                    system_prompt_append="Connection test only. Reply OK without calling any tools.",
                )
                try:
                    turn = client.prompt(
                        sid,
                        "Connection test. Reply OK.",
                        policy=DenyAllPolicy(),
                        timeout=30.0,
                    )
                finally:
                    with contextlib.suppress(Exception):
                        client.close_session(sid)
                if not turn.text.strip():
                    raise ModelSetupError("Antigravity 没有完成连接验证，请重试。")
            except ModelSetupError:
                raise
            except Exception as exc:
                notice = classify_provider_issue(exc, provider="agy")
                if notice is not None:
                    raise ModelSetupError(notice["short_error"]) from exc
                raise ModelSetupError("Antigravity 连接验证失败，请检查登录状态或更换模型。") from exc
            finally:
                client.close()

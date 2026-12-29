"""Mac screen stream ingestor: secret redaction, sliding-window coalescing, and rolling keyframe pruning."""
from __future__ import annotations

import base64
from dataclasses import dataclass, field
import datetime as _dt
import json
import math
import os
from pathlib import Path
import re
import secrets
import threading
import time
from typing import Any
from urllib.parse import urlsplit

from stream_store import EgressPolicy, StreamEventWrite, StreamStore

SCREEN_ROUTING_FLAGS = frozenset({"search", "situational", "dream", "pulse"})

# Non-overridable password managers and system authentication surfaces.
BUILTIN_EXCLUDED_BUNDLES: frozenset[str] = frozenset({
    "com.1password.1password",
    "com.agilebits.onepassword7",
    "com.bitwarden.desktop",
    "com.apple.keychainaccess",
    "com.apple.passwords",
    "org.keepassxc.keepassxc",
    "com.apple.securityagent",
    "com.apple.localauthentication.uiagent",
})

DEFAULT_LOCAL_ONLY_BUNDLES: tuple[str, ...] = (
    "com.tencent.xinWeChat",
)

BROWSER_BUNDLES: frozenset[str] = frozenset({
    "com.google.chrome",
    "com.apple.safari",
    "company.thebrowser.browser",
    "com.microsoft.edgemac",
    "com.brave.browser",
    "org.mozilla.firefox",
})

IDE_BUNDLES: frozenset[str] = frozenset({
    "com.todesktop.230313mzl4w4u92",  # Cursor
    "com.microsoft.vscode",
    "com.apple.dt.xcode",
    "com.jetbrains.intellij",
    "com.jetbrains.pycharm",
    "dev.zed.zed",
})

INCOGNITO_TITLE_MARKERS: tuple[str, ...] = (
    "incognito",
    "private browsing",
    "inprivate",
    "无痕",
    "无痕式",
    "私密浏览",
)

DEFAULT_SCREEN_CONFIG: dict[str, Any] = {
    "enabled": False,
    "mode": "full",  # "off" | "metadata_only" | "full"
    "keyframe_retention_hours": 24,  # 0 means OCR-then-discard
    "keyframe_max_mb": 200,
    "default_egress_policy": "redacted_cloud_ok",  # "redacted_cloud_ok" | "local_only"
    "excluded_apps": [],
    "local_only_apps": list(DEFAULT_LOCAL_ONLY_BUNDLES),
}

SEGMENT_MAX_DURATION_SEC = 600.0
SEGMENT_MAX_CHARS = 12_000
SEGMENT_IDLE_SEAL_SEC = 180.0
BRIEF_SWITCH_GUARD_SEC = 8.0
RECENT_LINE_WINDOW = 80

# Deterministic local secret redaction patterns (runs BEFORE SQLite write).
_PEM_PRIVATE_KEY_RE = re.compile(
    r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----",
    re.MULTILINE,
)
_API_TOKEN_RE = re.compile(
    r"\b(?:"
    r"sk-(?:proj-|ant-[a-z0-9_-]*|live-|test-)?[A-Za-z0-9_-]{20,}"
    r"|gh[pousr]_[A-Za-z0-9]{20,}"
    r"|AIza[0-9A-Za-z_-]{30,}"
    r"|AKIA[0-9A-Z]{16}"
    r"|xox[baprs]-[0-9A-Za-z-]{10,}"
    r"|Bearer\s+[A-Za-z0-9._~+/-]{24,}=*"
    r")",
)
_JWT_RE = re.compile(r"\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b")
_OTP_RE = re.compile(
    r"((?:验证码|校验码|动态码|动态密码|一次性密码|verification\s+code|security\s+code|otp)\s*[:：是为]?\s*)(\d{4,8})\b",
    re.IGNORECASE,
)
_CARD_CANDIDATE_RE = re.compile(r"\b(?:\d[ -]?){15,19}\b")


def _luhn_valid(digits: str) -> bool:
    if not (15 <= len(digits) <= 19) or not digits.isdigit():
        return False
    total = 0
    for idx, ch in enumerate(reversed(digits)):
        n = ord(ch) - 48
        if idx % 2 == 1:
            n *= 2
            if n > 9:
                n -= 9
        total += n
    return total % 10 == 0


def redact_screen_secrets(text: str) -> tuple[str, int]:
    """Deterministically scrub credentials, tokens, keys, card numbers, and OTPs before persistence."""
    if not text:
        return "", 0
    count = 0

    def _sub_fixed(pattern: re.Pattern[str], source: str) -> str:
        nonlocal count
        out, n = pattern.subn("[REDACTED_SECRET]", source)
        count += n
        return out

    cleaned = _sub_fixed(_PEM_PRIVATE_KEY_RE, text)
    cleaned = _sub_fixed(_JWT_RE, cleaned)
    cleaned = _sub_fixed(_API_TOKEN_RE, cleaned)

    def _otp_repl(m: re.Match[str]) -> str:
        nonlocal count
        count += 1
        return f"{m.group(1)}[REDACTED_OTP]"

    cleaned = _OTP_RE.sub(_otp_repl, cleaned)

    def _card_repl(m: re.Match[str]) -> str:
        nonlocal count
        digits = re.sub(r"[^0-9]", "", m.group(0))
        if _luhn_valid(digits):
            count += 1
            return "[REDACTED_CARD]"
        return m.group(0)

    cleaned = _CARD_CANDIDATE_RE.sub(_card_repl, cleaned)
    return cleaned, count


def _config_path(data_dir: str | Path) -> Path:
    return Path(data_dir) / "screen" / "config.json"


def _frames_root(data_dir: str | Path) -> Path:
    return Path(data_dir) / "screen_frames"


def load_screen_config(data_dir: str | Path) -> dict[str, Any]:
    cfg = dict(DEFAULT_SCREEN_CONFIG)
    cfg["excluded_apps"] = list(DEFAULT_SCREEN_CONFIG["excluded_apps"])
    cfg["local_only_apps"] = list(DEFAULT_SCREEN_CONFIG["local_only_apps"])
    path = _config_path(data_dir)
    if path.is_file():
        try:
            loaded = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(loaded, dict):
                if isinstance(loaded.get("enabled"), bool):
                    cfg["enabled"] = loaded["enabled"]
                if loaded.get("mode") in ("off", "metadata_only", "full"):
                    cfg["mode"] = loaded["mode"]
                if isinstance(loaded.get("keyframe_retention_hours"), (int, float)):
                    cfg["keyframe_retention_hours"] = max(0, min(168, int(loaded["keyframe_retention_hours"])))
                if isinstance(loaded.get("keyframe_max_mb"), (int, float)):
                    cfg["keyframe_max_mb"] = max(0, min(2048, int(loaded["keyframe_max_mb"])))
                if loaded.get("default_egress_policy") in ("redacted_cloud_ok", "local_only"):
                    cfg["default_egress_policy"] = loaded["default_egress_policy"]
                if isinstance(loaded.get("excluded_apps"), list):
                    cfg["excluded_apps"] = [str(x).strip() for x in loaded["excluded_apps"] if str(x).strip()]
                if isinstance(loaded.get("local_only_apps"), list):
                    cfg["local_only_apps"] = [str(x).strip() for x in loaded["local_only_apps"] if str(x).strip()]
        except Exception:
            pass
    if not cfg["enabled"]:
        cfg["effective_mode"] = "off"
    else:
        cfg["effective_mode"] = cfg["mode"]
    return cfg


def save_screen_config(data_dir: str | Path, updates: dict[str, Any]) -> dict[str, Any]:
    cfg = load_screen_config(data_dir)
    cfg.pop("effective_mode", None)
    if "enabled" in updates:
        if type(updates["enabled"]) is not bool:
            raise ValueError("enabled must be a boolean")
        cfg["enabled"] = updates["enabled"]
    if "mode" in updates:
        if updates["mode"] not in ("off", "metadata_only", "full"):
            raise ValueError("mode must be one of off, metadata_only, full")
        cfg["mode"] = updates["mode"]
    if "keyframe_retention_hours" in updates:
        raw_h = updates["keyframe_retention_hours"]
        if isinstance(raw_h, bool) or not isinstance(raw_h, (int, float)) or not math.isfinite(float(raw_h)):
            raise ValueError("keyframe_retention_hours must be an integer in 0..168")
        val = int(raw_h)
        if not 0 <= val <= 168:
            raise ValueError("keyframe_retention_hours must be 0..168")
        cfg["keyframe_retention_hours"] = val
    if "keyframe_max_mb" in updates:
        raw_mb = updates["keyframe_max_mb"]
        if isinstance(raw_mb, bool) or not isinstance(raw_mb, (int, float)) or not math.isfinite(float(raw_mb)):
            raise ValueError("keyframe_max_mb must be an integer in 0..2048")
        val = int(raw_mb)
        if not 0 <= val <= 2048:
            raise ValueError("keyframe_max_mb must be 0..2048")
        cfg["keyframe_max_mb"] = val
    if "default_egress_policy" in updates:
        if updates["default_egress_policy"] not in ("redacted_cloud_ok", "local_only"):
            raise ValueError("default_egress_policy must be redacted_cloud_ok or local_only")
        cfg["default_egress_policy"] = updates["default_egress_policy"]
    if "excluded_apps" in updates:
        if not isinstance(updates["excluded_apps"], list):
            raise ValueError("excluded_apps must be a list of bundle IDs")
        cfg["excluded_apps"] = sorted({str(x).strip() for x in updates["excluded_apps"] if str(x).strip()})
    if "local_only_apps" in updates:
        if not isinstance(updates["local_only_apps"], list):
            raise ValueError("local_only_apps must be a list of bundle IDs")
        cfg["local_only_apps"] = sorted({str(x).strip() for x in updates["local_only_apps"] if str(x).strip()})

    path = _config_path(data_dir)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    tmp = path.with_name(f".config.{os.getpid()}.{secrets.token_hex(4)}.tmp")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(cfg, fh, ensure_ascii=False, indent=2)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
        os.chmod(path, 0o600)
    except BaseException:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass
        raise

    if cfg["keyframe_retention_hours"] == 0:
        prune_screen_keyframes(data_dir, retention_hours=0, max_mb=0)
    return load_screen_config(data_dir)


def _normalize_url_target(url: str) -> tuple[str, str]:
    raw = str(url or "").strip()
    if not raw:
        return "", ""
    try:
        parsed = urlsplit(raw)
        host = (parsed.hostname or "").lower()
        seg = next((p for p in parsed.path.split("/") if p), "")
        target = f"{host}/{seg}" if (host and seg) else host
        return target, host
    except Exception:
        return "", ""


def _normalize_context_key(app_bundle: str, app_name: str, window_title: str, url: str) -> tuple[str, str, str]:
    bundle = str(app_bundle or "").strip().lower()
    title = str(window_title or "").strip()
    url_target, domain = _normalize_url_target(url)
    if bundle in BROWSER_BUNDLES and url_target:
        return bundle, url_target, domain
    if bundle in IDE_BUNDLES and title:
        # Cursor / VS Code / Xcode window titles typically end with `— <ProjectName>` or ` - <ProjectName>`.
        for sep in (" — ", " - ", " – "):
            if sep in title:
                parts = [p.strip() for p in title.split(sep) if p.strip()]
                if len(parts) >= 2:
                    return bundle, parts[-1][:80], domain
    return bundle or app_name.strip().lower(), title[:80], domain


def _is_privacy_blocked(
    *,
    app_bundle: str,
    window_title: str,
    is_private_window: bool,
    secure_input: bool,
    cfg: dict[str, Any],
) -> bool:
    if secure_input or is_private_window:
        return True
    bundle_l = str(app_bundle or "").strip().lower()
    if bundle_l in BUILTIN_EXCLUDED_BUNDLES:
        return True
    excluded_set = {str(b).strip().lower() for b in (cfg.get("excluded_apps") or [])}
    if bundle_l and bundle_l in excluded_set:
        return True
    title_l = str(window_title or "").lower()
    if title_l and any(marker in title_l for marker in INCOGNITO_TITLE_MARKERS):
        return True
    return False


def _resolve_egress_policy(app_bundle: str, cfg: dict[str, Any]) -> EgressPolicy:
    bundle_l = str(app_bundle or "").strip().lower()
    local_only_set = {str(b).strip().lower() for b in (cfg.get("local_only_apps") or [])}
    if bundle_l and bundle_l in local_only_set:
        return "local_only"
    default_pol = str(cfg.get("default_egress_policy") or "redacted_cloud_ok")
    return "local_only" if default_pol == "local_only" else "redacted_cloud_ok"


def _norm_line(line: str) -> str:
    return re.sub(r"\s+", " ", line).strip()


def _char_bigrams(text: str) -> set[str]:
    if len(text) < 2:
        return {text} if text else set()
    return {text[i : i + 2] for i in range(len(text) - 1)}


def _is_near_duplicate_line(candidate: str, recent: list[str]) -> bool:
    if candidate in recent:
        return True
    if len(candidate) < 8:
        return False
    c_bg = _char_bigrams(candidate)
    if not c_bg:
        return False
    for prev in recent:
        if abs(len(prev) - len(candidate)) > max(6, int(len(candidate) * 0.25)):
            continue
        p_bg = _char_bigrams(prev)
        union = len(c_bg | p_bg)
        if union > 0 and (len(c_bg & p_bg) / union) >= 0.85:
            return True
    return False


@dataclass
class _ActiveScreenSegment:
    event_id: str
    context_key: tuple[str, str]
    app_bundle: str
    app_name: str
    window_title: str
    url: str
    domain: str
    capture_mode: str
    egress_policy: EgressPolicy
    timezone_offset: int | None
    device_id: str
    start_at: float
    end_at: float
    lines: list[str] = field(default_factory=list)
    recent_norm: list[str] = field(default_factory=list)
    keyframe_refs: list[str] = field(default_factory=list)
    frame_count: int = 0
    total_chars: int = 0
    redacted_secret_count: int = 0
    visual_only: bool = True

    def append_observation(
        self,
        *,
        captured_at: float,
        window_title: str,
        url: str,
        ocr_text: str,
        keyframe_ref: str,
        capture_mode: str,
        redacted_count: int,
    ) -> bool:
        self.end_at = max(self.end_at, captured_at)
        if window_title:
            self.window_title = window_title
        if url:
            self.url = url
        if capture_mode == "full":
            self.capture_mode = "ocr_and_keyframe" if keyframe_ref else "ocr_only"
        self.frame_count += 1
        self.redacted_secret_count += redacted_count
        if keyframe_ref and keyframe_ref not in self.keyframe_refs:
            self.keyframe_refs.append(keyframe_ref)
            if len(self.keyframe_refs) > 12:
                self.keyframe_refs = self.keyframe_refs[-12:]

        added = False
        for raw_ln in str(ocr_text or "").splitlines():
            norm = _norm_line(raw_ln)
            if not norm or _is_near_duplicate_line(norm, self.recent_norm):
                continue
            if self.total_chars + len(norm) + 1 > SEGMENT_MAX_CHARS:
                break
            self.lines.append(norm)
            self.recent_norm.append(norm)
            if len(self.recent_norm) > RECENT_LINE_WINDOW:
                self.recent_norm = self.recent_norm[-RECENT_LINE_WINDOW:]
            self.total_chars += len(norm) + 1
            added = True
        if self.total_chars >= 40:
            self.visual_only = False
        return added

    def to_event_write(self, *, boundary_complete: bool) -> StreamEventWrite:
        header_parts = [p for p in (self.app_name or self.app_bundle, self.window_title or self.domain) if p]
        title = " · ".join(header_parts)[:160] if header_parts else "Mac 屏幕活动"
        header_line = f"[屏幕活动 | {title}]"
        if self.url:
            url_target, _ = _normalize_url_target(self.url)
            if url_target:
                header_line += f" ({url_target})"
        body = "\n".join(self.lines)
        text = f"{header_line}\n{body}".strip() if body else header_line

        tags = [t for t in ("mac_screen", self.app_name, self.domain) if t]
        if self.visual_only:
            tags.append("visual_only")
        return StreamEventWrite(
            id=self.event_id,
            modality="screen",
            channel="mac_screen",
            device_id=self.device_id,
            start_at=self.start_at,
            end_at=self.end_at,
            timezone_offset=self.timezone_offset,
            boundary_complete=boundary_complete,
            title=title,
            text=text,
            actors=({"name": "我", "role": "owner"},),
            tags=tuple(dict.fromkeys(tags[:8])),
            facets={
                "app_bundle": self.app_bundle,
                "app_name": self.app_name,
                "window_title": self.window_title[:200],
                "url": _normalize_url_target(self.url)[0],
                "domain": self.domain,
                "capture_mode": self.capture_mode,
                "frame_count": self.frame_count,
                "keyframe_refs": list(self.keyframe_refs),
                "ocr_char_count": self.total_chars,
                "visual_only": self.visual_only,
                "redacted_secret_count": self.redacted_secret_count,
            },
            origin_ref=f"momoagent://screen/{self.event_id}",
            trust_level="observed_ambient",
            egress_policy=self.egress_policy,
            routing_flags=SCREEN_ROUTING_FLAGS,
        )


class ScreenStreamIngestor:
    """Coalesces discrete Swift screen observations into bounded semantic StreamEvents."""

    def __init__(self, data_dir: str | Path) -> None:
        self.data_dir = Path(data_dir)
        self._lock = threading.Lock()
        self._active: _ActiveScreenSegment | None = None
        self._pending_switch: _ActiveScreenSegment | None = None

    def _new_segment(
        self,
        *,
        context_key: tuple[str, str],
        app_bundle: str,
        app_name: str,
        window_title: str,
        url: str,
        domain: str,
        capture_mode: str,
        egress_policy: EgressPolicy,
        timezone_offset: int | None,
        device_id: str,
        captured_at: float,
    ) -> _ActiveScreenSegment:
        stamp = _dt.datetime.fromtimestamp(captured_at, _dt.timezone.utc).strftime("%Y%m%d%H%M%S")
        dev_short = re.sub(r"[^A-Za-z0-9]", "", device_id)[:8] or "mac"
        eid = f"screen:{dev_short}:{stamp}_{secrets.token_hex(3)}"
        return _ActiveScreenSegment(
            event_id=eid,
            context_key=context_key,
            app_bundle=app_bundle,
            app_name=app_name,
            window_title=window_title,
            url=url,
            domain=domain,
            capture_mode=capture_mode,
            egress_policy=egress_policy,
            timezone_offset=timezone_offset,
            device_id=device_id,
            start_at=captured_at,
            end_at=captured_at,
        )

    def ingest_observation(
        self,
        stream_store: StreamStore,
        obs: dict[str, Any],
    ) -> dict[str, Any]:
        cfg = load_screen_config(self.data_dir)
        if not cfg.get("enabled") or cfg.get("mode") == "off":
            return {"accepted": False, "reason": "disabled"}

        app_bundle = str(obs.get("app_bundle") or "").strip()
        app_name = str(obs.get("app_name") or "").strip()
        window_title = str(obs.get("window_title") or "").strip()
        url = str(obs.get("url") or "").strip()
        secure_input = bool(obs.get("secure_input", False))
        is_private_window = bool(obs.get("is_private_window", False))
        keyframe_ref = str(obs.get("keyframe_ref") or "").strip()

        if _is_privacy_blocked(
            app_bundle=app_bundle,
            window_title=window_title,
            is_private_window=is_private_window,
            secure_input=secure_input,
            cfg=cfg,
        ):
            if keyframe_ref:
                _unlink_keyframe_safely(self.data_dir, keyframe_ref)
            return {"accepted": False, "reason": "privacy_blocked"}

        raw_ts = obs.get("captured_at")
        if raw_ts is None:
            captured_at = time.time()
        elif isinstance(raw_ts, bool) or not isinstance(raw_ts, (int, float)) or not math.isfinite(float(raw_ts)):
            raise ValueError("captured_at must be a finite number")
        else:
            captured_at = float(raw_ts)
        tz_off = obs.get("timezone_offset")
        if type(tz_off) is not int or not -64800 <= tz_off <= 64800:
            tz_off = None
        device_id = str(obs.get("device_id") or "mac-local")
        raw_ocr = str(obs.get("ocr_text") or "")
        capture_mode = "metadata_only" if cfg.get("mode") == "metadata_only" else str(obs.get("capture_mode") or "full")
        if capture_mode == "metadata_only":
            raw_ocr = ""
            if keyframe_ref:
                _unlink_keyframe_safely(self.data_dir, keyframe_ref)
                keyframe_ref = ""
        elif int(cfg.get("keyframe_retention_hours") or 0) == 0 and keyframe_ref:
            _unlink_keyframe_safely(self.data_dir, keyframe_ref)
            keyframe_ref = ""

        redacted_ocr, redacted_count = redact_screen_secrets(raw_ocr)
        redacted_title, title_redacted = redact_screen_secrets(window_title)
        redacted_count += title_redacted

        bundle_k, target_k, domain = _normalize_context_key(app_bundle, app_name, redacted_title, url)
        context_key = (bundle_k, target_k)
        egress_policy = _resolve_egress_policy(app_bundle, cfg)

        to_write: list[StreamEventWrite] = []
        active_id = ""
        with self._lock:
            cur = self._active
            if cur is not None:
                idle_gap = max(0.0, captured_at - cur.end_at)
                duration = max(0.0, captured_at - cur.start_at)
                same_ctx = (cur.context_key == context_key and cur.egress_policy == egress_policy)
                if same_ctx:
                    if self._pending_switch is not None:
                        to_write.append(self._pending_switch.to_event_write(boundary_complete=True))
                        self._pending_switch = None
                    if (
                        idle_gap >= SEGMENT_IDLE_SEAL_SEC
                        or duration >= SEGMENT_MAX_DURATION_SEC
                        or cur.total_chars >= SEGMENT_MAX_CHARS
                    ):
                        to_write.append(cur.to_event_write(boundary_complete=True))
                        self._active = None
                elif idle_gap >= SEGMENT_IDLE_SEAL_SEC:
                    to_write.append(cur.to_event_write(boundary_complete=True))
                    self._active = None
                    if self._pending_switch is not None:
                        to_write.append(self._pending_switch.to_event_write(boundary_complete=True))
                        self._pending_switch = None
                else:
                    # Guard against brief (< 8s) transient peeks breaking a long focus block,
                    # while coalescing sustained observations in the new context into one segment.
                    pend = self._pending_switch
                    if pend is not None and pend.context_key == context_key and pend.egress_policy == egress_policy:
                        pend.append_observation(
                            captured_at=captured_at,
                            window_title=redacted_title,
                            url=url,
                            ocr_text=redacted_ocr,
                            keyframe_ref=keyframe_ref,
                            capture_mode=capture_mode,
                            redacted_count=redacted_count,
                        )
                        if (captured_at - pend.start_at) >= BRIEF_SWITCH_GUARD_SEC:
                            to_write.append(cur.to_event_write(boundary_complete=True))
                            self._active = pend
                            self._pending_switch = None
                        to_write.append(pend.to_event_write(boundary_complete=False))
                        active_id = pend.event_id
                    else:
                        if pend is not None:
                            to_write.append(pend.to_event_write(boundary_complete=True))
                        pend = self._new_segment(
                            context_key=context_key,
                            app_bundle=app_bundle,
                            app_name=app_name,
                            window_title=redacted_title,
                            url=url,
                            domain=domain,
                            capture_mode=capture_mode,
                            egress_policy=egress_policy,
                            timezone_offset=tz_off,
                            device_id=device_id,
                            captured_at=captured_at,
                        )
                        pend.append_observation(
                            captured_at=captured_at,
                            window_title=redacted_title,
                            url=url,
                            ocr_text=redacted_ocr,
                            keyframe_ref=keyframe_ref,
                            capture_mode=capture_mode,
                            redacted_count=redacted_count,
                        )
                        self._pending_switch = pend
                        to_write.append(pend.to_event_write(boundary_complete=False))
                        active_id = pend.event_id

            if not active_id:
                if self._active is None:
                    self._active = self._new_segment(
                        context_key=context_key,
                        app_bundle=app_bundle,
                        app_name=app_name,
                        window_title=redacted_title,
                        url=url,
                        domain=domain,
                        capture_mode=capture_mode,
                        egress_policy=egress_policy,
                        timezone_offset=tz_off,
                        device_id=device_id,
                        captured_at=captured_at,
                    )
                self._active.append_observation(
                    captured_at=captured_at,
                    window_title=redacted_title,
                    url=url,
                    ocr_text=redacted_ocr,
                    keyframe_ref=keyframe_ref,
                    capture_mode=capture_mode,
                    redacted_count=redacted_count,
                )
                to_write.append(self._active.to_event_write(boundary_complete=False))
                active_id = self._active.event_id

        committed = stream_store.upsert_events(to_write)
        return {
            "accepted": True,
            "event_id": active_id,
            "egress_policy": egress_policy,
            "redacted_secret_count": redacted_count,
            "committed": len(committed),
        }

    def flush_idle(self, stream_store: StreamStore, *, now: float | None = None, force: bool = False) -> int:
        ref_now = time.time() if now is None else float(now)
        sealed: list[StreamEventWrite] = []
        with self._lock:
            if self._pending_switch is not None and (force or (ref_now - self._pending_switch.end_at) >= SEGMENT_IDLE_SEAL_SEC):
                sealed.append(self._pending_switch.to_event_write(boundary_complete=True))
                self._pending_switch = None
            if self._active is not None and (force or (ref_now - self._active.end_at) >= SEGMENT_IDLE_SEAL_SEC):
                sealed.append(self._active.to_event_write(boundary_complete=True))
                self._active = None
        if not sealed:
            return 0
        return len(stream_store.upsert_events(sealed))


def _unlink_keyframe_safely(data_dir: Path, rel_ref: str) -> None:
    root = _frames_root(data_dir).resolve()
    try:
        candidate = (root / rel_ref).resolve()
        if candidate.is_relative_to(root) and candidate.is_file():
            candidate.unlink(missing_ok=True)
    except OSError:
        pass


def prune_screen_keyframes(
    data_dir: str | Path,
    *,
    retention_hours: int | None = None,
    max_mb: int | None = None,
    now: float | None = None,
) -> dict[str, int]:
    """Delete expired (> retention_hours) and oldest excess (> max_mb) screen keyframes."""
    root = _frames_root(data_dir)
    if not root.is_dir():
        return {"deleted": 0, "remaining_bytes": 0}
    cfg = load_screen_config(data_dir)
    keep_hours = int(cfg["keyframe_retention_hours"]) if retention_hours is None else max(0, int(retention_hours))
    cap_bytes = (int(cfg["keyframe_max_mb"]) if max_mb is None else max(0, int(max_mb))) * 1024 * 1024
    ref_now = time.time() if now is None else float(now)
    cutoff = ref_now - keep_hours * 3600.0

    files: list[tuple[float, int, Path]] = []
    for p in root.rglob("*"):
        if not p.is_file():
            continue
        try:
            st = p.stat()
            files.append((st.st_mtime, st.st_size, p))
        except OSError:
            continue

    deleted = 0
    kept: list[tuple[float, int, Path]] = []
    for mtime, size, path in files:
        if keep_hours == 0 or mtime < cutoff:
            try:
                path.unlink(missing_ok=True)
                deleted += 1
            except OSError:
                kept.append((mtime, size, path))
        else:
            kept.append((mtime, size, path))

    kept.sort(key=lambda item: item[0])  # oldest first
    total_bytes = sum(item[1] for item in kept)
    idx = 0
    while total_bytes > cap_bytes and idx < len(kept):
        _, size, path = kept[idx]
        try:
            path.unlink(missing_ok=True)
            total_bytes -= size
            deleted += 1
        except OSError:
            pass
        idx += 1

    # Remove empty date subdirectories.
    for sub in sorted(root.iterdir(), reverse=True):
        if sub.is_dir():
            try:
                next(sub.iterdir())
            except StopIteration:
                try:
                    sub.rmdir()
                except OSError:
                    pass
    return {"deleted": deleted, "remaining_bytes": max(0, total_bytes)}


def load_event_keyframes(
    data_dir: str | Path,
    facets: dict[str, Any],
    *,
    max_frames: int = 3,
) -> list[dict[str, Any]]:
    """Load up to `max_frames` recent local compressed keyframes for explicit on-demand inspection."""
    refs = facets.get("keyframe_refs") if isinstance(facets, dict) else None
    if not isinstance(refs, list) or not refs:
        return []
    root = _frames_root(data_dir).resolve()
    out: list[dict[str, Any]] = []
    for rel in refs[-max(1, min(3, int(max_frames))) :]:
        if not isinstance(rel, str) or not rel:
            continue
        try:
            candidate = (root / rel).resolve()
            if not candidate.is_relative_to(root) or not candidate.is_file():
                continue
            raw = candidate.read_bytes()
            if not raw or len(raw) > 2_000_000:
                continue
            out.append({
                "ref": rel,
                "mime_type": "image/jpeg",
                "byte_count": len(raw),
                "data_base64": base64.b64encode(raw).decode("ascii"),
            })
        except OSError:
            continue
    return out

"""Mac screen stream ingestor: privacy wall, secret redaction, segment coalescing, and keyframe pruning."""
from __future__ import annotations

import base64
from collections import deque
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
DEFAULT_LOCAL_ONLY_BUNDLES: tuple[str, ...] = ("com.tencent.xinWeChat",)
INCOGNITO_TITLE_MARKERS: tuple[str, ...] = (
    "incognito", "private browsing", "inprivate", "无痕", "无痕式", "私密浏览",
)
DEFAULT_SCREEN_CONFIG: dict[str, Any] = {
    "enabled": False,
    "mode": "full",
    "keyframe_retention_hours": 24,
    "keyframe_max_mb": 200,
    "default_egress_policy": "redacted_cloud_ok",
    "excluded_apps": [],
    "local_only_apps": list(DEFAULT_LOCAL_ONLY_BUNDLES),
}

SEGMENT_MAX_DURATION_SEC = 600.0
SEGMENT_MAX_CHARS = 12_000
SEGMENT_IDLE_SEAL_SEC = 180.0
RECENT_LINE_WINDOW = 80

_PEM_KEY_RE = re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----", re.M)
_API_TOKEN_RE = re.compile(
    r"\b(?:sk-(?:proj-|ant-[a-z0-9_-]*|live-|test-)?[A-Za-z0-9_-]{20,}"
    r"|gh[pousr]_[A-Za-z0-9]{20,}|AIza[0-9A-Za-z_-]{30,}|AKIA[0-9A-Z]{16}"
    r"|xox[baprs]-[0-9A-Za-z-]{10,}|Bearer\s+[A-Za-z0-9._~+/-]{24,}=*)"
)
_JWT_RE = re.compile(r"\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b")
_OTP_RE = re.compile(
    r"((?:验证码|校验码|动态码|动态密码|一次性密码|verification\s+code|security\s+code|otp)\s*[:：是为]?\s*)(\d{4,8})\b",
    re.I,
)
_CARD_RE = re.compile(r"\b\d(?:[ -]?\d){14,18}\b")


def _luhn_valid(digits: str) -> bool:
    if not (15 <= len(digits) <= 19 and digits.isdigit()):
        return False
    total = 0
    for idx, ch in enumerate(reversed(digits)):
        n = ord(ch) - 48
        if idx % 2 == 1:
            n = n * 2 - 9 if n > 4 else n * 2
        total += n
    return total % 10 == 0


def redact_screen_secrets(text: str) -> tuple[str, int]:
    """Deterministically scrub credentials, tokens, keys, card numbers, and OTPs before persistence."""
    if not text:
        return "", 0
    count = 0
    cleaned = text
    for pat in (_PEM_KEY_RE, _JWT_RE, _API_TOKEN_RE):
        cleaned, n = pat.subn("[REDACTED_SECRET]", cleaned)
        count += n

    def _otp(m: re.Match[str]) -> str:
        nonlocal count
        count += 1
        return f"{m.group(1)}[REDACTED_OTP]"

    def _card(m: re.Match[str]) -> str:
        nonlocal count
        if _luhn_valid(re.sub(r"[^0-9]", "", m.group(0))):
            count += 1
            return "[REDACTED_CARD]"
        return m.group(0)

    cleaned = _OTP_RE.sub(_otp, cleaned)
    cleaned = _CARD_RE.sub(_card, cleaned)
    return cleaned, count


def _config_path(data_dir: str | Path) -> Path:
    return Path(data_dir) / "screen" / "config.json"


def _frames_root(data_dir: str | Path) -> Path:
    return Path(data_dir) / "screen_frames"


def _unlink_keyframe_safely(data_dir: str | Path, rel_path: str) -> None:
    if not rel_path:
        return
    try:
        root = _frames_root(data_dir).resolve()
        candidate = (root / rel_path).resolve()
        if candidate.is_relative_to(root) and candidate.is_file():
            candidate.unlink(missing_ok=True)
    except OSError:
        pass


def _parse_int_field(val: Any, name: str, lo: int, hi: int) -> int:
    if isinstance(val, bool) or not isinstance(val, int) or not lo <= val <= hi:
        raise ValueError(f"{name} must be an integer in {lo}..{hi}")
    return val


def load_screen_config(data_dir: str | Path) -> dict[str, Any]:
    cfg = {**DEFAULT_SCREEN_CONFIG, "excluded_apps": [], "local_only_apps": list(DEFAULT_LOCAL_ONLY_BUNDLES)}
    path = _config_path(data_dir)
    if path.is_file():
        try:
            loaded = json.loads(path.read_text(encoding="utf-8"))
        except Exception:
            loaded = None
        if isinstance(loaded, dict):
            if isinstance(loaded.get("enabled"), bool):
                cfg["enabled"] = loaded["enabled"]
            if loaded.get("mode") in ("off", "metadata_only", "full"):
                cfg["mode"] = loaded["mode"]
            if not isinstance(loaded.get("keyframe_retention_hours"), bool) and isinstance(loaded.get("keyframe_retention_hours"), int):
                cfg["keyframe_retention_hours"] = max(0, min(168, loaded["keyframe_retention_hours"]))
            if not isinstance(loaded.get("keyframe_max_mb"), bool) and isinstance(loaded.get("keyframe_max_mb"), int):
                cfg["keyframe_max_mb"] = max(0, min(2048, loaded["keyframe_max_mb"]))
            if loaded.get("default_egress_policy") in ("redacted_cloud_ok", "local_only"):
                cfg["default_egress_policy"] = loaded["default_egress_policy"]
            for list_key in ("excluded_apps", "local_only_apps"):
                if isinstance(loaded.get(list_key), list):
                    cfg[list_key] = [str(x).strip() for x in loaded[list_key] if str(x).strip()]
    cfg["effective_mode"] = cfg["mode"] if cfg["enabled"] else "off"
    return cfg


def save_screen_config(data_dir: str | Path, updates: dict[str, Any]) -> dict[str, Any]:
    if not isinstance(updates, dict):
        raise ValueError("Screen config updates must be a JSON object")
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
        cfg["keyframe_retention_hours"] = _parse_int_field(updates["keyframe_retention_hours"], "keyframe_retention_hours", 0, 168)
    if "keyframe_max_mb" in updates:
        cfg["keyframe_max_mb"] = _parse_int_field(updates["keyframe_max_mb"], "keyframe_max_mb", 0, 2048)
    if "default_egress_policy" in updates:
        if updates["default_egress_policy"] not in ("redacted_cloud_ok", "local_only"):
            raise ValueError("default_egress_policy must be redacted_cloud_ok or local_only")
        cfg["default_egress_policy"] = updates["default_egress_policy"]
    for list_key in ("excluded_apps", "local_only_apps"):
        if list_key in updates:
            if not isinstance(updates[list_key], list):
                raise ValueError(f"{list_key} must be a list of bundle IDs")
            cfg[list_key] = sorted({str(x).strip() for x in updates[list_key] if str(x).strip()})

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
        tmp.unlink(missing_ok=True)
        raise
    if cfg["keyframe_retention_hours"] == 0:
        prune_screen_keyframes(data_dir, retention_hours=0, max_mb=0)
    return load_screen_config(data_dir)


def _url_target_and_domain(url: str) -> tuple[str, str]:
    raw = str(url or "").strip()
    if not raw:
        return "", ""
    try:
        parsed = urlsplit(raw)
        host = (parsed.hostname or "").lower()
        seg = next((p for p in parsed.path.split("/") if p), "")
        return (f"{host}/{seg}" if (host and seg) else host), host
    except Exception:
        return "", ""


def _is_privacy_blocked(
    *, app_bundle: str, window_title: str, is_private_window: bool, secure_input: bool, cfg: dict[str, Any],
) -> bool:
    if secure_input or is_private_window:
        return True
    bundle_l = app_bundle.strip().lower()
    if bundle_l in BUILTIN_EXCLUDED_BUNDLES:
        return True
    if bundle_l and bundle_l in {str(b).strip().lower() for b in (cfg.get("excluded_apps") or [])}:
        return True
    title_l = window_title.lower()
    return bool(title_l and any(marker in title_l for marker in INCOGNITO_TITLE_MARKERS))


def _resolve_egress(app_bundle: str, cfg: dict[str, Any]) -> EgressPolicy:
    bundle_l = app_bundle.strip().lower()
    if bundle_l and bundle_l in {str(b).strip().lower() for b in (cfg.get("local_only_apps") or [])}:
        return "local_only"
    return "local_only" if cfg.get("default_egress_policy") == "local_only" else "redacted_cloud_ok"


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
    recent_ring: deque[str] = field(default_factory=lambda: deque(maxlen=RECENT_LINE_WINDOW))
    recent_set: set[str] = field(default_factory=set)
    keyframe_refs: list[str] = field(default_factory=list)
    frame_count: int = 0
    total_chars: int = 0
    cap_reached: bool = False
    redacted_secret_count: int = 0

    def append(self, *, captured_at: float, window_title: str, url: str, ocr_text: str, keyframe_ref: str, capture_mode: str, redacted_count: int) -> None:
        self.end_at = max(self.end_at, captured_at)
        if window_title:
            self.window_title = window_title
        if url:
            self.url = url
        self.frame_count += 1
        self.redacted_secret_count += redacted_count
        if keyframe_ref and keyframe_ref not in self.keyframe_refs:
            self.keyframe_refs = [*self.keyframe_refs, keyframe_ref][-12:]
        if capture_mode == "full":
            self.capture_mode = "ocr_and_keyframe" if self.keyframe_refs else "ocr_only"
        for raw_ln in str(ocr_text or "").splitlines():
            norm = re.sub(r"\s+", " ", raw_ln).strip()
            if not norm or norm in self.recent_set:
                continue
            if self.total_chars + len(norm) + 1 > SEGMENT_MAX_CHARS:
                self.cap_reached = True
                break
            self.lines.append(norm)
            if len(self.recent_ring) == RECENT_LINE_WINDOW:
                self.recent_set.discard(self.recent_ring[0])
            self.recent_ring.append(norm)
            self.recent_set.add(norm)
            self.total_chars += len(norm) + 1

    def to_event_write(self, *, boundary_complete: bool) -> StreamEventWrite:
        title = " · ".join(p for p in (self.app_name or self.app_bundle, self.window_title or self.domain) if p)[:160] or "Mac 屏幕活动"
        url_target, _ = _url_target_and_domain(self.url)
        header = f"[屏幕活动 | {title}]" + (f" ({url_target})" if url_target else "")
        body = "\n".join(self.lines)
        visual_only = self.total_chars < 40
        tags = tuple(dict.fromkeys(t for t in ("mac_screen", self.app_name, self.domain, "visual_only" if visual_only else "") if t))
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
            text=f"{header}\n{body}".strip() if body else header,
            tags=tags,
            facets={
                "app_bundle": self.app_bundle, "app_name": self.app_name, "window_title": self.window_title[:200],
                "url": url_target, "domain": self.domain, "capture_mode": self.capture_mode,
                "frame_count": self.frame_count, "keyframe_refs": list(self.keyframe_refs),
                "ocr_char_count": self.total_chars, "visual_only": visual_only,
                "redacted_secret_count": self.redacted_secret_count,
            },
            origin_ref=f"momoagent://screen/{self.event_id}",
            trust_level="observed_ambient",
            egress_policy=self.egress_policy,
            routing_flags=SCREEN_ROUTING_FLAGS,
        )


class ScreenStreamIngestor:
    """Coalesces debounced Swift screen observations into bounded StreamEvents."""

    def __init__(self, data_dir: str | Path) -> None:
        self.data_dir = Path(data_dir)
        self._lock = threading.Lock()
        self._active: _ActiveScreenSegment | None = None

    def ingest_observation(self, stream_store: StreamStore, obs: dict[str, Any]) -> dict[str, Any]:
        cfg = load_screen_config(self.data_dir)
        keyframe_ref = str(obs.get("keyframe_ref") or "").strip()
        if not cfg["enabled"] or cfg["mode"] == "off":
            _unlink_keyframe_safely(self.data_dir, keyframe_ref)
            return {"accepted": False, "reason": "disabled"}

        app_bundle = str(obs.get("app_bundle") or "").strip()
        app_name = str(obs.get("app_name") or "").strip()
        window_title = str(obs.get("window_title") or "").strip()
        url = str(obs.get("url") or "").strip()
        if _is_privacy_blocked(
            app_bundle=app_bundle, window_title=window_title,
            is_private_window=bool(obs.get("is_private_window", False)),
            secure_input=bool(obs.get("secure_input", False)), cfg=cfg,
        ):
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
        capture_mode = "metadata_only" if cfg["mode"] == "metadata_only" else str(obs.get("capture_mode") or "full")
        raw_ocr = "" if capture_mode == "metadata_only" else str(obs.get("ocr_text") or "")
        if (capture_mode == "metadata_only" or cfg["keyframe_retention_hours"] == 0) and keyframe_ref:
            _unlink_keyframe_safely(self.data_dir, keyframe_ref)
            keyframe_ref = ""

        redacted_ocr, redacted_count = redact_screen_secrets(raw_ocr)
        redacted_title, title_redacted = redact_screen_secrets(window_title)
        redacted_count += title_redacted
        url_target, domain = _url_target_and_domain(url)
        context_key = (app_bundle.lower() or app_name.lower(), (url_target or redacted_title)[:80])
        egress = _resolve_egress(app_bundle, cfg)

        to_write: list[StreamEventWrite] = []
        with self._lock:
            cur = self._active
            if cur is not None:
                same_ctx = cur.context_key == context_key and cur.egress_policy == egress
                should_seal = (
                    not same_ctx
                    or (captured_at - cur.end_at) >= SEGMENT_IDLE_SEAL_SEC
                    or (captured_at - cur.start_at) >= SEGMENT_MAX_DURATION_SEC
                    or cur.total_chars >= SEGMENT_MAX_CHARS
                    or cur.cap_reached
                )
                if should_seal:
                    to_write.append(cur.to_event_write(boundary_complete=True))
                    self._active = None
            if self._active is None:
                stamp = _dt.datetime.fromtimestamp(captured_at, _dt.timezone.utc).strftime("%Y%m%d%H%M%S")
                dev_short = re.sub(r"[^A-Za-z0-9]", "", device_id)[:8] or "mac"
                self._active = _ActiveScreenSegment(
                    event_id=f"screen:{dev_short}:{stamp}_{secrets.token_hex(3)}",
                    context_key=context_key, app_bundle=app_bundle, app_name=app_name,
                    window_title=redacted_title, url=url, domain=domain, capture_mode=capture_mode,
                    egress_policy=egress, timezone_offset=tz_off, device_id=device_id,
                    start_at=captured_at, end_at=captured_at,
                )
            self._active.append(
                captured_at=captured_at, window_title=redacted_title, url=url,
                ocr_text=redacted_ocr, keyframe_ref=keyframe_ref,
                capture_mode=capture_mode, redacted_count=redacted_count,
            )
            to_write.append(self._active.to_event_write(boundary_complete=False))
            active_id = self._active.event_id

        stream_store.upsert_events(to_write)
        return {"accepted": True, "event_id": active_id, "egress_policy": egress, "redacted_secrets": redacted_count}

    def flush_idle(self, stream_store: StreamStore, *, now: float | None = None, force: bool = False) -> int:
        ref_now = time.time() if now is None else float(now)
        with self._lock:
            if self._active is None or (not force and (ref_now - self._active.end_at) < SEGMENT_IDLE_SEAL_SEC):
                return 0
            sealed = self._active.to_event_write(boundary_complete=True)
            self._active = None
        stream_store.upsert_events([sealed])
        return 1


def prune_screen_keyframes(
    data_dir: str | Path, *, retention_hours: int | None = None, max_mb: int | None = None, now: float | None = None,
) -> dict[str, int]:
    root = _frames_root(data_dir)
    if not root.is_dir():
        return {"deleted": 0, "remaining_bytes": 0}
    cfg = load_screen_config(data_dir)
    keep_hours = cfg["keyframe_retention_hours"] if retention_hours is None else max(0, int(retention_hours))
    cap_bytes = (cfg["keyframe_max_mb"] if max_mb is None else max(0, int(max_mb))) * 1024 * 1024
    cutoff = (time.time() if now is None else float(now)) - keep_hours * 3600.0

    deleted = 0
    kept: list[tuple[float, int, Path]] = []
    for p in root.rglob("*"):
        if not p.is_file():
            continue
        try:
            st = p.stat()
            if keep_hours == 0 or st.st_mtime < cutoff:
                p.unlink(missing_ok=True)
                deleted += 1
            else:
                kept.append((st.st_mtime, st.st_size, p))
        except OSError:
            continue

    kept.sort(key=lambda item: item[0])
    total_bytes = sum(size for _, size, _ in kept)
    for _, size, path in kept:
        if total_bytes <= cap_bytes:
            break
        try:
            path.unlink(missing_ok=True)
            total_bytes -= size
            deleted += 1
        except OSError:
            pass

    for sub in sorted(root.iterdir(), reverse=True):
        if sub.is_dir():
            try:
                sub.rmdir()
            except OSError:
                pass
    return {"deleted": deleted, "remaining_bytes": max(0, total_bytes)}


def load_event_keyframes(data_dir: str | Path, facets: dict[str, Any], *, max_frames: int = 3) -> list[dict[str, Any]]:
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
            if 0 < len(raw) <= 2_000_000:
                out.append({
                    "ref": rel,
                    "path": str(candidate),
                    "mime_type": "image/jpeg",
                    "byte_count": len(raw),
                    "data_base64": base64.b64encode(raw).decode("ascii"),
                })
        except OSError:
            continue
    return out

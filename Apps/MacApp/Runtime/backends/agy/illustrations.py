"""Self-contained Antigravity (`agy`) life illustration & reading cover generator (Nano Banana).

Strict compliance with Google Antigravity Additional Terms of Service Section 6 & MoMo security invariants:
- Reuses unmodified official `agy acp` via `AgyAcpClient` (`--stdio --disable-telemetry --sandbox
  --include-default-customizations=false --cli_dir_name momo-agent-acp`, `add_dirs=()`).
- Scene extraction (`prepare`) uses official ephemeral loopback HTTP MCP (`EphemeralMcpHttpServer`)
  exposing ONLY read-only `momo_search_memory` + `momo_read_memory_evidence` under `McpOnlyPolicy`
  with a bounded read budget (zero custom Python JSON tool loops).
- Image generation (`generate` & `generate_reading_cover`) invokes `agy`'s built-in `image-generator`
  subagent via official ACP `session/prompt` under fail-closed `ImageGeneratorOnlyPolicy`
  (denying all shell, filesystem, network, MCP, and non-image-generator subagent calls).
- Host-side generated image reads enforce strict `brain_root` containment, symlink rejection,
  pre-turn snapshot freshness/inode checks, Pillow decode verification, deterministic transparent
  sticker cutout (`ensure_transparent_sticker_ground`), and single-file cleanup.
"""
from __future__ import annotations

from collections.abc import Callable, Sequence
import contextlib
from dataclasses import dataclass
import base64
import io
import json
import os
from pathlib import Path
import re
import secrets
import stat
import tempfile
import threading
import time
from typing import Any
from urllib.parse import unquote, urlsplit

from backends.protocols import ModelSetupError
from backends.registry import read_configured_model, read_configured_provider
from provider_notice import (
    background_provider_hold,
    background_provider_request,
    require_background_provider,
)
from .acp_client import (
    AcpTimeoutError,
    AcpTurnResult,
    AgyAcpClient,
    DenyAllPolicy,
    ImageGeneratorOnlyPolicy,
    McpOnlyPolicy,
)
from .auth import AgyAuthProvider, record_quota_notice_if_exhausted
from .mcp_bridge import MOMO_MCP_TOOL_SPECS, EphemeralMcpHttpServer
from .oneshot import DEFAULT_ONESHOT_MODEL, AgyAcpPool, extract_json_payload
from .policies import redact_host_grant_tokens_in_payload

SCENE_MEMORY_MCP_TOOLS: frozenset[str] = frozenset({
    "momo_search_memory",
    "momo_read_memory_evidence",
})

DEFAULT_SCENE_TIMEOUT = 90.0
DEFAULT_IMAGE_TIMEOUT = 180.0
DEFAULT_MAX_SCENE_MEMORY_CALLS = 6
DEFAULT_AVAILABILITY_CACHE_TTL = 45.0
_NEGATIVE_AVAILABILITY_CACHE_TTL = 10.0
_NOT_SIGNED_IN_CACHE_TTL = 5.0

_ALLOWED_IMAGE_SUFFIXES = frozenset({".png", ".jpg", ".jpeg", ".webp"})
_MIN_IMAGE_BYTES = 1024
_MAX_IMAGE_BYTES = 25 * 1024 * 1024
_MAX_IMAGE_PIXELS = 25_000_000
_MIN_CUTOUT_OPAQUE_RATIO = 0.01
_MAX_CUTOUT_OPAQUE_RATIO = 0.95
_MTIME_SKEW_SECONDS = 2.0

_ABS_IMAGE_PATH_RE = re.compile(r"(?:file://)?(/[^\s\"'<>`()\[\]{}]+\.(?:png|jpe?g|webp))", re.IGNORECASE)

_AGY_ART_BG_NOTE = (
    "\nAGY rendering note: Render the outer canvas as a pure flat solid #FFFFFF white background "
    "(no gradients, shadows, frames, or borders) so MoMo's deterministic edge-connected cutout removes it cleanly. "
    "Keep all interior shapes of MoMo (#FAF9F5 warm ivory), props, and the mineral spot solidly opaque with crisp edges."
)

# Process-wide lock serializing AGY image generation to concurrency 1 (conservative quota & zero RAM at idle).
_IMAGE_GEN_LOCK = threading.Lock()

# Short-lived shared availability cache so Settings UI polling does not spam `agy usage` subprocesses.
_AVAILABILITY_CACHE_LOCK = threading.Lock()
_AVAILABILITY_CACHE: dict[tuple[str, str], tuple[float, dict[str, Any]]] = {}


def clear_availability_cache() -> None:
    """Clear the module-level AGY illustration availability cache (primarily for tests)."""
    with _AVAILABILITY_CACHE_LOCK:
        _AVAILABILITY_CACHE.clear()


def _default_brain_root() -> Path:
    return (Path.home() / ".gemini" / "antigravity-cli" / "brain").resolve()


def _character_reference_path() -> Path:
    return Path(__file__).resolve().parents[2] / "momo_character_reference.png"


def _scene_memory_tool_specs() -> list[dict[str, Any]]:
    return [spec for spec in MOMO_MCP_TOOL_SPECS if spec.get("name") in SCENE_MEMORY_MCP_TOOLS]


def _strip_outer_markdown_fence(raw_text: str) -> str:
    text = (raw_text or "").strip()
    if not text.startswith("```"):
        return text
    lines = text.splitlines()
    if lines and lines[0].startswith("```"):
        lines = lines[1:]
    if lines and lines[-1].strip() == "```":
        lines = lines[:-1]
    return "\n".join(lines).strip()


def _normalize_path_str(raw: str) -> str:
    val = str(raw or "").strip()
    if not val or "\x00" in val:
        return ""
    if val.lower().startswith("file://"):
        parsed = urlsplit(val)
        return unquote(parsed.path or "")
    return val


@dataclass(frozen=True)
class _BrainSnapshot:
    root: Path
    started_at: float
    existing_paths: frozenset[Path]
    existing_inodes: frozenset[tuple[int, int]]


def _snapshot_brain_images(brain_root: Path) -> _BrainSnapshot:
    resolved_root = brain_root.resolve()
    started_at = time.time()
    paths: set[Path] = set()
    inodes: set[tuple[int, int]] = set()
    if resolved_root.is_dir():
        for dirpath, dirnames, filenames in os.walk(resolved_root, followlinks=False):
            # Prune hidden internal directories (`.user_uploaded`, `.system_generated`, etc.).
            dirnames[:] = [d for d in dirnames if not d.startswith(".")]
            base = Path(dirpath)
            for fname in filenames:
                if fname.startswith("."):
                    continue
                fpath = base / fname
                if fpath.suffix.lower() not in _ALLOWED_IMAGE_SUFFIXES:
                    continue
                if fpath.is_symlink():
                    continue
                with contextlib.suppress(OSError):
                    real_p = fpath.resolve(strict=True)
                    st = real_p.stat()
                    if stat.S_ISREG(st.st_mode):
                        paths.add(real_p)
                        inodes.add((st.st_dev, st.st_ino))
    return _BrainSnapshot(
        root=resolved_root,
        started_at=started_at,
        existing_paths=frozenset(paths),
        existing_inodes=frozenset(inodes),
    )


def _iter_strings(obj: Any):
    if isinstance(obj, str):
        yield obj
    elif isinstance(obj, dict):
        for v in obj.values():
            yield from _iter_strings(v)
    elif isinstance(obj, (list, tuple)):
        for item in obj:
            yield from _iter_strings(item)


def _extract_candidate_paths_from_turn(turn: AcpTurnResult) -> list[str]:
    candidates: list[str] = []
    seen: set[str] = set()

    def _add(raw: Any) -> None:
        if not isinstance(raw, str):
            return
        norm = _normalize_path_str(raw)
        if norm and norm not in seen:
            seen.add(norm)
            candidates.append(norm)

    # 1. Parsed JSON {"image_path": "..."} in assistant reply text.
    if turn.text:
        with contextlib.suppress(ValueError):
            parsed = extract_json_payload(turn.text, prefer_object=True)
            if isinstance(parsed, dict):
                for key in ("image_path", "imagePath", "file_path", "path"):
                    if key in parsed:
                        _add(parsed.get(key))

    # 2. Image paths reported in invoke_subagent tool_calls / session updates.
    for collection in (turn.tool_calls, turn.updates):
        for entry in collection or ():
            if not isinstance(entry, dict):
                continue
            for text in _iter_strings(entry):
                for match in _ABS_IMAGE_PATH_RE.findall(text):
                    _add(match)

    # 3. Regex match in assistant text.
    if turn.text:
        for match in _ABS_IMAGE_PATH_RE.findall(turn.text):
            _add(match)

    return candidates


def _scan_new_brain_images(
    snapshot: _BrainSnapshot,
    *,
    session_id: str,
    slug: str,
) -> list[Path]:
    """Fallback discovery of newly created non-hidden images in `brain_root` matching `slug` or `session_id`."""
    if not snapshot.root.is_dir():
        return []

    def _scan_dir(root_dir: Path) -> list[Path]:
        found: list[Path] = []
        if not root_dir.is_dir():
            return found
        for dirpath, dirnames, filenames in os.walk(root_dir, followlinks=False):
            dirnames[:] = [d for d in dirnames if not d.startswith(".")]
            base = Path(dirpath)
            for fname in filenames:
                if fname.startswith("."):
                    continue
                fpath = base / fname
                if fpath.suffix.lower() not in _ALLOWED_IMAGE_SUFFIXES or fpath.is_symlink():
                    continue
                try:
                    real_p = fpath.resolve(strict=True)
                    if not real_p.is_relative_to(snapshot.root):
                        continue
                    rel_parts = real_p.relative_to(snapshot.root).parts
                    if any(part.startswith(".") for part in rel_parts):
                        continue
                    st = real_p.stat()
                    if not stat.S_ISREG(st.st_mode):
                        continue
                    if real_p in snapshot.existing_paths or (st.st_dev, st.st_ino) in snapshot.existing_inodes:
                        continue
                    if st.st_mtime < snapshot.started_at - _MTIME_SKEW_SECONDS:
                        continue
                    found.append(real_p)
                except OSError:
                    continue
        return found

    # Prefer the exact session subdir first, then fall back to brain_root.
    session_dir = snapshot.root / session_id if session_id else None
    new_in_session = _scan_dir(session_dir) if (session_dir is not None and session_dir.is_dir()) else []
    new_all = new_in_session if new_in_session else _scan_dir(snapshot.root)
    if not new_all:
        return []

    # 1. Unique filename hint match (zero concurrent-session collision).
    if slug:
        slug_matches = [p for p in new_all if slug in p.name]
        if len(slug_matches) == 1:
            return slug_matches
        if len(slug_matches) > 1:
            return []

    # 2. Single newly created image file inside this exact session dir.
    if len(new_in_session) == 1:
        return new_in_session

    # 3. Single newly created image file across brain_root.
    if len(new_all) == 1:
        return new_all

    return []


def _validate_brain_image_path(raw_path: str | Path, snapshot: _BrainSnapshot) -> Path:
    """Hard security gate executed BEFORE reading a single byte from disk."""
    norm = _normalize_path_str(str(raw_path))
    if not norm:
        raise ValueError("Empty candidate image path")
    raw_p = Path(norm)
    if not raw_p.is_absolute():
        raise ValueError(f"Rejected relative candidate image path: {norm!r}")
    if raw_p.is_symlink():
        raise ValueError(f"Rejected symlink candidate image path: {norm!r}")

    try:
        candidate_real = raw_p.resolve(strict=True)
    except OSError as exc:
        raise ValueError(f"Candidate image path does not exist: {norm!r}") from exc

    if not candidate_real.is_relative_to(snapshot.root):
        raise ValueError(f"Candidate image path escapes Antigravity brain root: {candidate_real}")

    rel_parts = candidate_real.relative_to(snapshot.root).parts
    if not rel_parts or any(part.startswith(".") for part in rel_parts):
        raise ValueError(f"Candidate image path targets hidden/internal brain directory: {candidate_real}")

    if candidate_real.suffix.lower() not in _ALLOWED_IMAGE_SUFFIXES:
        raise ValueError(f"Unsupported generated image extension: {candidate_real.suffix!r}")

    try:
        st = candidate_real.stat()
    except OSError as exc:
        raise ValueError(f"Failed stating candidate image path: {candidate_real}") from exc

    if not stat.S_ISREG(st.st_mode):
        raise ValueError(f"Candidate image path is not a regular file: {candidate_real}")

    if candidate_real in snapshot.existing_paths or (st.st_dev, st.st_ino) in snapshot.existing_inodes:
        raise ValueError(f"Candidate image existed before generation turn: {candidate_real}")

    if st.st_mtime < snapshot.started_at - _MTIME_SKEW_SECONDS:
        raise ValueError(f"Candidate image mtime predates generation turn: {candidate_real}")

    if st.st_size < _MIN_IMAGE_BYTES or st.st_size > _MAX_IMAGE_BYTES:
        raise ValueError(f"Candidate image size out of bounds ({st.st_size} bytes)")

    return candidate_real


def _read_decode_and_cleanup_brain_image(verified_path: Path, snapshot: _BrainSnapshot):
    """Read (with O_NOFOLLOW + fstat), Pillow-verify, and convert a validated brain image into RGBA, then delete ONLY that file."""
    from PIL import Image

    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(str(verified_path), flags)
        try:
            st = os.fstat(fd)
            if not stat.S_ISREG(st.st_mode):
                raise ValueError(f"Verified image is not a regular file: {verified_path}")
            if (st.st_dev, st.st_ino) in snapshot.existing_inodes:
                raise ValueError(f"Verified image inode predates generation turn: {verified_path}")
            if st.st_size < _MIN_IMAGE_BYTES or st.st_size > _MAX_IMAGE_BYTES:
                raise ValueError(f"Verified image size out of bounds ({st.st_size} bytes)")
            with os.fdopen(fd, "rb") as fh:
                fd = -1
                raw_bytes = fh.read(_MAX_IMAGE_BYTES + 1)
        finally:
            if fd >= 0:
                with contextlib.suppress(OSError):
                    os.close(fd)
    finally:
        # Best-effort cleanup strictly confined to the single verified newly created image file.
        with contextlib.suppress(OSError):
            if (
                verified_path.is_relative_to(snapshot.root)
                and verified_path not in snapshot.existing_paths
                and not verified_path.is_symlink()
            ):
                verified_path.unlink(missing_ok=True)

    if len(raw_bytes) < _MIN_IMAGE_BYTES or len(raw_bytes) > _MAX_IMAGE_BYTES:
        raise ValueError(f"Generated image byte length out of bounds ({len(raw_bytes)})")

    with Image.open(io.BytesIO(raw_bytes)) as probe:
        if probe.width * probe.height > _MAX_IMAGE_PIXELS:
            raise ValueError(f"Generated image pixel count exceeds limit ({probe.width}x{probe.height})")
        probe.verify()

    with Image.open(io.BytesIO(raw_bytes)) as loaded:
        loaded.load()
        if loaded.width < 16 or loaded.height < 16 or loaded.width * loaded.height > _MAX_IMAGE_PIXELS:
            raise ValueError(f"Generated image dimensions invalid ({loaded.width}x{loaded.height})")
        return loaded.convert("RGBA")


def _finalize_life_illustration_png(rgba_image) -> bytes:
    """Normalize to 1024x1024, apply deterministic transparent sticker cutout, and validate subject coverage."""
    from PIL import Image, ImageOps
    from life_illustration_generator import ImageRejected, ensure_transparent_sticker_ground

    rgba = rgba_image.convert("RGBA")
    if rgba.size != (1024, 1024):
        already_transparent = rgba.getchannel("A").getextrema()[0] < 32
        fitted = ImageOps.contain(rgba, (1024, 1024), method=Image.Resampling.LANCZOS)
        bg = (255, 255, 255, 0) if already_transparent else (255, 255, 255, 255)
        canvas = Image.new("RGBA", (1024, 1024), bg)
        canvas.paste(fitted, ((1024 - fitted.width) // 2, (1024 - fitted.height) // 2), fitted)
        rgba = canvas

    buf = io.BytesIO()
    rgba.save(buf, format="PNG")
    cutout_png = ensure_transparent_sticker_ground(buf.getvalue())

    with Image.open(io.BytesIO(cutout_png)) as verified:
        verified.load()
        out_rgba = verified.convert("RGBA")
        if out_rgba.size != (1024, 1024):
            raise ImageRejected(f"Unexpected cutout dimensions: {out_rgba.size}")
        alpha_hist = out_rgba.getchannel("A").histogram()
        opaque_pixels = sum(alpha_hist[25:])
        opaque_ratio = opaque_pixels / float(1024 * 1024)
        if opaque_ratio < _MIN_CUTOUT_OPAQUE_RATIO or opaque_ratio > _MAX_CUTOUT_OPAQUE_RATIO:
            raise ImageRejected(
                f"Life illustration cutout failed background separation (opaque_ratio={opaque_ratio:.3f})"
            )
        visible = Image.new("RGBA", out_rgba.size, "#FAF9F5")
        visible.alpha_composite(out_rgba)
        if all(lo == hi for lo, hi in visible.convert("RGB").getextrema()):
            raise ImageRejected("Life illustration contains no visible color variation")

    return cutout_png


def _finalize_reading_cover_png(rgba_image) -> bytes:
    """Normalize to 1536x1024 opaque editorial cover PNG."""
    from PIL import Image, ImageOps
    from life_illustration_generator import ImageRejected

    rgb = rgba_image.convert("RGB")
    if rgb.size != (1536, 1024):
        rgb = ImageOps.fit(rgb, (1536, 1024), method=Image.Resampling.LANCZOS)
    if all(lo == hi for lo, hi in rgb.getextrema()):
        raise ImageRejected("Reading cover image contains no visible color variation")
    out = io.BytesIO()
    rgb.save(out, format="PNG", optimize=True)
    return out.getvalue()


class AgyIllustrationGenerator:
    """Self-contained Antigravity (`agy`) IllustrationGenerator using native ACP MCP & Nano Banana."""

    def __init__(
        self,
        data: Path | str,
        *,
        auth: AgyAuthProvider | None = None,
        client_factory: Callable[[Path], AgyAcpClient] | None = None,
        pool: AgyAcpPool | None = None,
        model: str = "",
        brain_root: Path | None = None,
        scene_timeout: float = DEFAULT_SCENE_TIMEOUT,
        image_timeout: float = DEFAULT_IMAGE_TIMEOUT,
        max_scene_memory_calls: int = DEFAULT_MAX_SCENE_MEMORY_CALLS,
        availability_cache_ttl: float = DEFAULT_AVAILABILITY_CACHE_TTL,
        image_lock: threading.Lock | None = None,
    ) -> None:
        self.data = Path(data)
        self._auth = auth if auth is not None else AgyAuthProvider()
        self._use_shared_cache = auth is None
        self._client_factory = client_factory
        self._pool = pool
        self._explicit_model = str(model or "").strip()
        self._brain_root = Path(brain_root) if brain_root is not None else _default_brain_root()
        self._scene_timeout = float(scene_timeout)
        self._image_timeout = float(image_timeout)
        self._max_scene_memory_calls = max(1, int(max_scene_memory_calls))
        self._availability_cache_ttl = max(0.0, float(availability_cache_ttl))
        self._image_lock = image_lock if image_lock is not None else _IMAGE_GEN_LOCK
        self._local_cache: tuple[float, dict[str, Any]] | None = None

    def _resolve_model(self) -> str:
        if self._explicit_model:
            return self._explicit_model
        _, cfg_model = read_configured_model(self.data)
        return cfg_model or DEFAULT_ONESHOT_MODEL

    def _has_local_memory_index(self) -> bool:
        try:
            return any(
                (self.data / rel).exists()
                for rel in ("memories", "profile/memories", "hermes/memories", "context/context.sqlite")
            )
        except Exception:
            return False

    def _get_cached_availability(self, cache_key: tuple[str, str], now: float) -> dict[str, Any] | None:
        if self._availability_cache_ttl <= 0.0:
            return None
        if self._use_shared_cache:
            with _AVAILABILITY_CACHE_LOCK:
                entry = _AVAILABILITY_CACHE.get(cache_key)
                if entry is not None and now < entry[0]:
                    return dict(entry[1])
            return None
        if self._local_cache is not None and now < self._local_cache[0]:
            return dict(self._local_cache[1])
        return None

    def _store_cached_availability(
        self,
        cache_key: tuple[str, str],
        payload: dict[str, Any],
        *,
        ttl: float,
        now: float,
    ) -> None:
        if self._availability_cache_ttl <= 0.0 or ttl <= 0.0:
            return
        expires_at = now + min(ttl, self._availability_cache_ttl)
        if self._use_shared_cache:
            with _AVAILABILITY_CACHE_LOCK:
                _AVAILABILITY_CACHE[cache_key] = (expires_at, dict(payload))
        else:
            self._local_cache = (expires_at, dict(payload))

    def availability(self) -> dict[str, Any]:
        provider = read_configured_provider(self.data)
        if not provider:
            return {"provider": None, "supported": False, "service_status": "not_signed_in"}
        if provider.lower() != "agy":
            return {"provider": provider, "supported": False, "service_status": "unsupported_provider"}

        binary = self._auth.binary()
        if not binary:
            return {"provider": "agy", "supported": False, "service_status": "unavailable"}

        # Always check live provider_notice cooldowns before consulting the status cache.
        hold = background_provider_hold(self.data, "agy")
        if hold is not None:
            kind = str(hold.get("kind") or "").strip().lower()
            if kind == "quota":
                return {"provider": "agy", "supported": False, "service_status": "quota_exhausted"}
            if kind == "auth":
                return {"provider": "agy", "supported": False, "service_status": "not_signed_in"}
            return {"provider": "agy", "supported": False, "service_status": "unavailable"}

        now = time.monotonic()
        cache_key = (str(self.data.resolve()), binary)
        cached = self._get_cached_availability(cache_key, now)
        if cached is not None:
            return cached

        try:
            auth_status = self._auth.status()
        except ModelSetupError:
            result = {"provider": "agy", "supported": False, "service_status": "unavailable"}
            self._store_cached_availability(cache_key, result, ttl=_NEGATIVE_AVAILABILITY_CACHE_TTL, now=now)
            return result
        except Exception:
            result = {"provider": "agy", "supported": False, "service_status": "unavailable"}
            self._store_cached_availability(cache_key, result, ttl=_NEGATIVE_AVAILABILITY_CACHE_TTL, now=now)
            return result

        if not auth_status.connected:
            result = {"provider": "agy", "supported": False, "service_status": "not_signed_in"}
            self._store_cached_availability(cache_key, result, ttl=_NOT_SIGNED_IN_CACHE_TTL, now=now)
            return result

        quota = auth_status.quota if auth_status.quota is not None else self._auth.quota()
        if quota is not None and quota.exhausted:
            record_quota_notice_if_exhausted(self.data, quota)
            result = {"provider": "agy", "supported": False, "service_status": "quota_exhausted"}
            self._store_cached_availability(cache_key, result, ttl=_NEGATIVE_AVAILABILITY_CACHE_TTL, now=now)
            return result

        result = {"provider": "agy", "supported": True, "service_status": "ready"}
        self._store_cached_availability(cache_key, result, ttl=self._availability_cache_ttl, now=now)
        return result

    def _run_ephemeral_acp(
        self,
        fn: Callable[[AgyAcpClient, str], Any],
        *,
        system_prompt_append: str,
        model: str,
        mcp_servers: Sequence[dict[str, Any]] = (),
        init_timeout: float = 30.0,
        session_timeout: float = 30.0,
        stop: threading.Event | None = None,
    ) -> Any:
        if self._pool is not None:
            return self._pool.run_ephemeral(
                fn,
                system_prompt_append=system_prompt_append,
                model=model,
                mcp_servers=mcp_servers,
                acquire_timeout=session_timeout,
                stop=stop,
            )

        with tempfile.TemporaryDirectory(prefix="momo-agy-illust-") as tmp:
            work_dir = Path(tmp)
            client = (
                self._client_factory(work_dir)
                if self._client_factory is not None
                else AgyAcpClient(cwd=work_dir, add_dirs=())
            )
            sid = ""
            try:
                client.start(init_timeout=init_timeout)
                sid = client.new_session(
                    cwd=work_dir,
                    system_prompt_append=system_prompt_append,
                    model=model,
                    mcp_servers=mcp_servers,
                    timeout=session_timeout,
                )
                return fn(client, sid)
            finally:
                if sid and client.alive:
                    with contextlib.suppress(Exception):
                        client.close_session(sid, timeout=3.0)
                client.close()

    def _extract_scene_text(
        self,
        evidence_prompt: str,
        *,
        allow_memory_tools: bool = True,
        stop: threading.Event | None = None,
    ) -> str:
        from life_illustration_generator import SCENE_POLICY

        require_background_provider(self.data, "agy")
        use_tools = bool(allow_memory_tools and self._has_local_memory_index())
        model = self._resolve_model()

        with background_provider_request(self.data, "agy"):
            if use_tools:
                tool_specs = _scene_memory_tool_specs()
                calls_lock = threading.Lock()
                call_count = [0]

                def _handle_memory_mcp(tool_name: str, args: dict[str, Any]) -> Any:
                    if stop is not None and stop.is_set():
                        raise RuntimeError("Scene extraction cancelled")
                    if tool_name not in SCENE_MEMORY_MCP_TOOLS:
                        raise ValueError(f"Unsupported scene memory tool: {tool_name}")
                    with calls_lock:
                        if call_count[0] >= self._max_scene_memory_calls:
                            return {
                                "error": (
                                    f"Memory lookup budget ({self._max_scene_memory_calls}) exhausted. "
                                    "Stop calling tools and output the final SUMMARY and BRIEF lines (or SKIP) now."
                                )
                            }
                        call_count[0] += 1
                    from memory_search import execute_search_tool

                    host_name = "search_memory" if tool_name == "momo_search_memory" else "read_memory_evidence"
                    clean_args = {k: v for k, v in (args or {}).items() if v is not None}
                    result = execute_search_tool(self.data, host_name, clean_args)
                    return redact_host_grant_tokens_in_payload(result)

                system_append = (
                    f"{SCENE_POLICY}\n\n"
                    "AGY 执行边界：禁止调用任何 shell、文件读写、网页搜索或子代理工具。"
                    "如需消歧人名、昵称或宠物背景，只能通过原生 MoMo MCP 工具 "
                    "`momo_search_memory` 与 `momo_read_memory_evidence` 只读查询"
                    f"（本轮最多共 {self._max_scene_memory_calls} 次）。"
                    "最终只输出两行中文（SUMMARY: ... 与 BRIEF: ...），或只输出 SKIP。"
                )
                policy = McpOnlyPolicy(allowed_tools=SCENE_MEMORY_MCP_TOOLS, allowed_servers=("momo",))

                with EphemeralMcpHttpServer(
                    name="momo",
                    tool_specs=tool_specs,
                    call_tool=_handle_memory_mcp,
                    server_name="momo-scene-memory-mcp",
                    max_result_chars=12_000,
                ) as mcp_server:
                    turn: AcpTurnResult = self._run_ephemeral_acp(
                        lambda client, sid: client.prompt(
                            sid,
                            evidence_prompt,
                            policy=policy,
                            timeout=self._scene_timeout,
                            stop=stop,
                        ),
                        system_prompt_append=system_append,
                        model=model,
                        mcp_servers=[mcp_server.mcp_server_config()],
                        stop=stop,
                    )
            else:
                system_append = (
                    f"{SCENE_POLICY}\n\n"
                    "AGY 执行边界：禁止调用任何工具。直接基于所给资料输出两行中文（SUMMARY: ... 与 BRIEF: ...），或只输出 SKIP。"
                )
                policy = DenyAllPolicy()
                turn = self._run_ephemeral_acp(
                    lambda client, sid: client.prompt(
                        sid,
                        evidence_prompt,
                        policy=policy,
                        timeout=self._scene_timeout,
                        stop=stop,
                    ),
                    system_prompt_append=system_append,
                    model=model,
                    mcp_servers=(),
                    stop=stop,
                )

        result = _strip_outer_markdown_fence(turn.text)
        if not result or len(result.encode("utf-8")) > 24_000:
            raise ValueError("Scene extraction did not return a complete bounded brief")
        return result

    def prepare(self, evidence: Any, *, stop: threading.Event | None = None) -> str:
        from recording_summary import chunks

        enriched = evidence
        if isinstance(evidence, dict) and "life_context" not in evidence and self._has_local_memory_index():
            try:
                from life_context import build_life_context_pack

                span_texts: list[str] = []
                timestamps: list[float] = []
                for passage in evidence.get("passages") or []:
                    for span in passage.get("spans") or []:
                        if span.get("text"):
                            span_texts.append(str(span["text"]))
                        if isinstance(span.get("recorded_at"), (int, float)):
                            timestamps.append(float(span["recorded_at"]))
                window = (min(timestamps), max(timestamps)) if timestamps else None
                life_ctx = build_life_context_pack(
                    self.data,
                    texts=span_texts,
                    exclude_window=window,
                    include_core_memory=True,
                    include_situation=False,
                    recall_limit=8,
                    max_recall_chars=2600,
                )
                if life_ctx:
                    enriched = dict(evidence, life_context=life_ctx)
            except Exception:
                enriched = evidence

        encoded = json.dumps(enriched, ensure_ascii=False, separators=(",", ":"))
        parts = chunks(encoded, 48_000)
        if len(parts) == 1:
            return self._extract_scene_text("EVIDENCE_JSON=" + encoded, allow_memory_tools=True, stop=stop)

        notes = [
            self._extract_scene_text(
                f"资料片段 {index + 1}/{len(parts)}（可能从 JSON 字段中间续接）：\n" + part,
                allow_memory_tools=False,
                stop=stop,
            )
            for index, part in enumerate(parts)
        ]
        combined = "\n\n".join(notes)
        while len(combined.encode("utf-8")) > 48_000:
            combined = "\n\n".join(
                self._extract_scene_text("汇总以下全部场景摘录：\n" + part, allow_memory_tools=False, stop=stop)
                for part in chunks(combined, 48_000)
            )
        return self._extract_scene_text(
            "从全部摘录选一个有证据的具体瞬间，提炼单幅小插画简报：\n" + combined,
            allow_memory_tools=True,
            stop=stop,
        )

    @contextlib.contextmanager
    def _acquire_image_lock(self, *, stop: threading.Event | None = None):
        while True:
            if stop is not None and stop.is_set():
                raise AcpTimeoutError("AGY illustration generation cancelled")
            if self._image_lock.acquire(timeout=0.2 if stop is not None else -1):
                break
        try:
            if stop is not None and stop.is_set():
                raise AcpTimeoutError("AGY illustration generation cancelled")
            yield
        finally:
            self._image_lock.release()

    def _run_image_subagent_turn(
        self,
        *,
        system_prompt_append: str,
        prompt_blocks: str | Sequence[dict[str, Any]],
        slug: str,
        remember_response: Callable[[str], None] | None = None,
        stop: threading.Event | None = None,
    ):
        from life_illustration_generator import ImageRejected

        if stop is not None and stop.is_set():
            raise AcpTimeoutError("AGY illustration generation cancelled")
        require_background_provider(self.data, "agy")
        model = self._resolve_model()
        policy = ImageGeneratorOnlyPolicy()

        with self._acquire_image_lock(stop=stop), background_provider_request(self.data, "agy"):
            require_background_provider(self.data, "agy")

            def _exec(client: AgyAcpClient, sid: str):
                if remember_response is not None:
                    remember_response(f"agy:{sid}")
                snapshot = _snapshot_brain_images(self._brain_root)
                turn = client.prompt(
                    sid,
                    prompt_blocks,
                    policy=policy,
                    timeout=self._image_timeout,
                    stop=stop,
                )

                raw_candidates = _extract_candidate_paths_from_turn(turn)
                fallback_candidates = _scan_new_brain_images(snapshot, session_id=sid, slug=slug)
                ordered: list[str | Path] = list(raw_candidates)
                seen_norm = {_normalize_path_str(str(p)) for p in ordered}
                for fb in fallback_candidates:
                    fb_str = str(fb)
                    if fb_str not in seen_norm:
                        seen_norm.add(fb_str)
                        ordered.append(fb)

                last_error = "image-generator did not produce a valid image path"
                for cand in ordered:
                    try:
                        verified = _validate_brain_image_path(cand, snapshot)
                    except ValueError as exc:
                        last_error = str(exc)
                        continue
                    try:
                        return _read_decode_and_cleanup_brain_image(verified, snapshot)
                    except Exception as exc:
                        raise ImageRejected(f"Generated image failed decode verification: {exc}") from exc

                raise ImageRejected(f"AGY image generation returned no valid image ({last_error})")

            return self._run_ephemeral_acp(
                _exec,
                system_prompt_append=system_prompt_append,
                model=model,
                mcp_servers=(),
                stop=stop,
            )

    def generate(
        self,
        brief: str,
        request_id: str,
        remember_response: Callable[[str], None],
        *,
        stop: threading.Event | None = None,
    ) -> bytes:
        from life_illustration_generator import ART_POLICY

        _ = request_id  # Preserved for IllustrationGenerator protocol parity.
        ref_bytes = _character_reference_path().read_bytes()
        ref_b64 = base64.b64encode(ref_bytes).decode("ascii")
        slug = f"momo_life_{secrets.token_hex(6)}"

        system_append = (
            f"{ART_POLICY}{_AGY_ART_BG_NOTE}\n\n"
            "Execution rules (STRICT):\n"
            "- Do NOT run any shell commands (no sips/cp/mv/ls/python), do NOT read/write/edit files, and do NOT invoke any other tools.\n"
            "- Call `invoke_subagent` with `TypeName='image-generator'` ONCE, wait for it to finish, "
            "and return ONLY a single raw JSON object `{\"image_path\": \"<exact saved path>\"}`."
        )
        blocks: list[dict[str, Any]] = [
            {"type": "image", "data": ref_b64, "mimeType": "image/png"},
            {
                "type": "text",
                "text": (
                    f"Scene brief to illustrate:\n{brief}\n\n"
                    "Output requirements:\n"
                    "- 1:1 square (1024x1024), pure flat solid #FFFFFF outer background, zero text/labels/borders.\n"
                    "- Match the attached MoMo character reference silhouette and editorial spot-sticker style board.\n"
                    f"- Include filename hint `{slug}` in your image-generator brief.\n"
                    "Do NOT run any shell commands (no sips/cp/mv/ls), do NOT write/edit files, and do NOT invoke any other tools. "
                    "Call `invoke_subagent` with `TypeName='image-generator'` ONCE, wait for it to finish, "
                    "and return ONLY a single raw JSON object `{\"image_path\": \"<exact saved path>\"}`."
                ),
            },
        ]

        rgba = self._run_image_subagent_turn(
            system_prompt_append=system_append,
            prompt_blocks=blocks,
            slug=slug,
            remember_response=remember_response,
            stop=stop,
        )
        return _finalize_life_illustration_png(rgba)

    def generate_reading_cover(
        self,
        *,
        title: str,
        hook: str = "",
        reason: str = "",
        source: str = "",
        topic_slug: str = "",
        request_id: str | None = None,
        stop: threading.Event | None = None,
    ) -> bytes:
        from life_illustration_generator import READING_COVER_POLICY

        _ = request_id
        lines = [
            f"Article title: {str(title or '').strip()[:180]}",
            f"Editorial hook: {str(hook or '').strip()[:180]}",
        ]
        if reason:
            lines.append(f"Reader angle: {str(reason).strip()[:180]}")
        if topic_slug:
            lines.append(f"Topic theme: {str(topic_slug).strip()[:80]}")
        if source:
            lines.append(f"Publication context: {str(source).strip()[:80]}")
        lines.append("Compose one quiet, text-free conceptual magazine cover plate capturing this theme.")
        brief = "\n".join(lines)
        slug = f"momo_cover_{secrets.token_hex(6)}"

        system_append = (
            f"{READING_COVER_POLICY}\n\n"
            "Execution rules (STRICT):\n"
            "- Do NOT run any shell commands (no sips/cp/mv/ls/python), do NOT read/write/edit files, and do NOT invoke any other tools.\n"
            "- Call `invoke_subagent` with `TypeName='image-generator'` ONCE, wait for it to finish, "
            "and return ONLY a single raw JSON object `{\"image_path\": \"<exact saved path>\"}`."
        )
        prompt_text = (
            f"{brief}\n\n"
            "Output requirements:\n"
            "- 3:2 landscape (1536x1024), full-bleed edge-to-edge opaque editorial magazine cover.\n"
            "- STRICT TEXT BAN: zero letters, words, Chinese characters, numbers, dates, captions, watermarks, or borders.\n"
            f"- Include filename hint `{slug}` in your image-generator brief.\n"
            "Do NOT run any shell commands (no sips/cp/mv/ls), do NOT write/edit files, and do NOT invoke any other tools. "
            "Call `invoke_subagent` with `TypeName='image-generator'` ONCE, wait for it to finish, "
            "and return ONLY a single raw JSON object `{\"image_path\": \"<exact saved path>\"}`."
        )

        rgba = self._run_image_subagent_turn(
            system_prompt_append=system_append,
            prompt_blocks=prompt_text,
            slug=slug,
            remember_response=None,
            stop=stop,
        )
        return _finalize_reading_cover_png(rgba)


__all__ = [
    "DEFAULT_AVAILABILITY_CACHE_TTL",
    "DEFAULT_IMAGE_TIMEOUT",
    "DEFAULT_MAX_SCENE_MEMORY_CALLS",
    "DEFAULT_SCENE_TIMEOUT",
    "SCENE_MEMORY_MCP_TOOLS",
    "AgyIllustrationGenerator",
    "clear_availability_cache",
]

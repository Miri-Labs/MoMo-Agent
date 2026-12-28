"""Portable single-file export, inspect, and atomic import for MoMo Agent data directories.

Zero third-party dependencies so it runs with both the bundled Python 3.14 runtime and
macOS system Python before virtualenv preparation.
"""
from __future__ import annotations

from collections.abc import Callable
from datetime import datetime, timezone
import errno
import fcntl
import hashlib
import io
import json
import os
from pathlib import Path
import posixpath
import re
import secrets
import shutil
import signal
import sqlite3
import stat
import tarfile
import tempfile
import time
from typing import Any

SCHEMA_VERSION = 1
ARCHIVE_FORMAT = "momo-agent-migration"
MANIFEST_MEMBER = "manifest.json"
CHECKSUMS_MEMBER = "checksums.json"
DATA_PREFIX = "data/"
STREAM_CHUNK_BYTES = 256 * 1024
MAX_MANIFEST_BYTES = 2 * 1024 * 1024
MAX_CHECKSUMS_BYTES = 64 * 1024 * 1024
PROGRESS_MIN_INTERVAL_S = 0.15
EXPORT_HEADROOM_BYTES = 64 * 1024 * 1024
IMPORT_HEADROOM_BYTES = 128 * 1024 * 1024

# Rebuildable caches, logs, local venv/node_modules, and ephemeral worktrees.
EXCLUDED_DIR_PREFIXES: tuple[str, ...] = (
    "agy/worktrees",
    "runtime/bytecode",
    "runtime/venv",
    "runtime/tools",
    "runtime/superagent",
    "runtime/backups",
    "life-illustrations-cache",
    "interest-reading-cache",
    "hermes/cache",
    "hermes/logs",
    "hermes/installs",
    "hermes/audio_cache",
    "hermes/image_cache",
    "superagent/dsh-home/storages/session_projcache",
)

# Machine-local wrappers and prepare markers regenerated automatically on startup.
EXCLUDED_REL_FILES: frozenset[str] = frozenset({
    "agy/bin/momo-cli",
    "superagent/state/momo-cli",
    "superagent/state/momo-runtime.patch.yml",
    "runtime/prepared.json",
})

# Machine-local AGY CLI session pointers in superagent/bridge.sqlite reference
# `~/.gemini/antigravity-cli/conversations/<id>.db` on the source Mac, which lives
# outside the MoMo data directory. Clear them on import so the target Mac opens a
# fresh session instead of trying to resume an orphaned session ID.
EPHEMERAL_BRIDGE_META_KEYS: tuple[str, ...] = (
    "agy_chat_session_id",
    "agy_chat_turns",
    "agy_chat_prompt_hash",
    "agy_chat_sessions_json",
    "agy_proactive_session_id",
    "agy_proactive_turns",
    "agy_proactive_prompt_hash",
)

# User-authored content roots where generic .lock/.log/.tmp suffixes must never be dropped.
USER_CONTENT_ROOTS: tuple[str, ...] = ("workspace", "memories", "hermes/memories", "profile/memories")
EXCLUDED_BASENAMES: frozenset[str] = frozenset({".DS_Store"})
RUNTIME_EXCLUDED_SUFFIXES: tuple[str, ...] = (".pid", ".lock", ".log", ".tmp", ".new")
SQLITE_CANDIDATE_SUFFIXES: tuple[str, ...] = (".sqlite", ".sqlite3", ".db")
SQLITE_SIDECAR_SUFFIXES: tuple[str, ...] = ("-wal", "-shm", "-journal")
CRITICAL_REL_FILES: frozenset[str] = frozenset({"connection.json", "api-key", "profile/config.yaml", "hermes/config.yaml"})

# Sensitive files whose mode is forced to 0600 on restore.
PRIVATE_REL_FILES: tuple[str, ...] = (
    "api-key",
    "connection.json",
    "push-gateway.json",
    "hermes/.env",
    "hermes/auth.json",
    "hermes/config.yaml",
    "profile/.env",
    "profile/auth.json",
    "profile/config.yaml",
    "connectors/config.json",
    "tailscale/tailscaled.state",
    "tailscale/node-name",
    "access/devices.sqlite3",
    "access/provider.json",
    "superagent/state/momo-bridge.json",
)

ProgressCallback = Callable[[dict[str, Any]], None]


class MigrationError(ValueError):
    """User-facing migration error raised on validation, locking, or I/O failure."""


def _emit(progress: ProgressCallback | None, payload: dict[str, Any]) -> None:
    if progress is not None:
        progress(payload)


def _is_user_content_path(rel_posix: str) -> bool:
    return any(rel_posix == root or rel_posix.startswith(root + "/") for root in USER_CONTENT_ROOTS)


def _is_excluded_dir(rel_posix: str, *, include_audio: bool, include_models: bool) -> bool:
    parts = rel_posix.split("/")
    if "__pycache__" in parts:
        return True
    for prefix in EXCLUDED_DIR_PREFIXES:
        if rel_posix == prefix or rel_posix.startswith(prefix + "/"):
            return True
    if not include_audio and (rel_posix == "context/audio" or rel_posix.startswith("context/audio/")):
        return True
    if not include_models and (rel_posix == "models" or rel_posix.startswith("models/")):
        return True
    return False


def _sqlite_sidecar_base(rel_posix: str) -> str | None:
    low = rel_posix.lower()
    for sfx in SQLITE_SIDECAR_SUFFIXES:
        if low.endswith(sfx):
            base = rel_posix[:-len(sfx)]
            if base.lower().endswith(SQLITE_CANDIDATE_SUFFIXES):
                return base
    return None


def _is_excluded_file(rel_posix: str) -> bool:
    name = rel_posix.rsplit("/", 1)[-1]
    if name in EXCLUDED_BASENAMES or rel_posix in EXCLUDED_REL_FILES:
        return True
    if _is_user_content_path(rel_posix):
        return False
    if _sqlite_sidecar_base(rel_posix) is not None:
        return True
    if any(name.endswith(sfx) for sfx in RUNTIME_EXCLUDED_SUFFIXES):
        return True
    if ".log." in name:
        return True
    if rel_posix.startswith("tailscale/tailscaled.log") and name.endswith(".txt"):
        return True
    if rel_posix.startswith("runtime/prepared-before-") and name.endswith(".json"):
        return True
    return False


def _is_within(child: Path, parent: Path) -> bool:
    try:
        child.resolve(strict=False).relative_to(parent.resolve(strict=False))
        return True
    except ValueError:
        return False


def _is_safe_internal_symlink(rel_dir: str, link_target: str, link_parent: Path, root: Path) -> bool:
    if not link_target or os.path.isabs(link_target) or "\x00" in link_target:
        return False
    # Reject symlinks that lexically traverse above root (e.g. ../../Agent/foo breaks under .Agent.importing.*).
    lexical = posixpath.normpath(posixpath.join(rel_dir or ".", link_target))
    if lexical == ".." or lexical.startswith("../") or lexical.startswith("/"):
        return False
    return _is_within((link_parent / link_target).resolve(strict=False), root)


def _strip_yaml_comment(value: str) -> str:
    in_single = False
    in_double = False
    for idx, ch in enumerate(value):
        if ch == "'" and not in_double:
            in_single = not in_single
        elif ch == '"' and not in_single:
            in_double = not in_double
        elif ch == "#" and not in_single and not in_double and (idx == 0 or value[idx - 1].isspace()):
            return value[:idx].strip()
    return value.strip()


def _read_model_summary(data_dir: Path) -> tuple[str, str]:
    try:
        from backends.registry import read_configured_model

        provider, model_name = read_configured_model(data_dir)
        if provider or model_name:
            return str(provider or "").strip(), str(model_name or "").strip()
    except Exception:
        pass

    from momo_agent import profile_directory

    cfg_path = profile_directory(data_dir) / "config.yaml"
    if not cfg_path.is_file():
        return "", ""
    try:
        raw = cfg_path.read_text(encoding="utf-8")
    except OSError:
        return "", ""
    try:
        parsed = json.loads(raw)
    except json.JSONDecodeError:
        parsed = None
    if isinstance(parsed, dict):
        model = parsed.get("model")
        if isinstance(model, dict):
            return str(model.get("provider") or "").strip(), str(model.get("default") or "").strip()
        return str(parsed.get("provider") or "").strip(), str(parsed.get("model") or "").strip()

    # Section-aware stdlib YAML fallback scoped strictly to `model:` or top-level keys.
    provider = ""
    model_name = ""
    in_model_block = False
    model_indent = -1
    for line in raw.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        indent = len(line) - len(line.lstrip(" "))
        if in_model_block and indent <= model_indent:
            in_model_block = False
        if ":" not in stripped:
            continue
        key, rest = stripped.split(":", 1)
        key = key.strip()
        val = _strip_yaml_comment(rest).strip('"').strip("'")
        if indent == 0 and key == "model" and not val:
            in_model_block = True
            model_indent = indent
            continue
        if in_model_block:
            if key == "provider" and not provider:
                provider = val
            elif key in ("default", "model") and val and not model_name:
                model_name = val
        elif indent == 0:
            if key == "provider" and not provider:
                provider = val
            elif key == "model" and val and not model_name:
                model_name = val
    return provider, model_name


def _read_day_start_hour(data_dir: Path) -> int | None:
    for rel, key in (
        ("runtime/transcript-reading.json", "early_transcript_hour"),
        ("runtime/day-boundary.json", "day_start_hour"),
    ):
        cfg = data_dir / rel
        if not cfg.is_file():
            continue
        try:
            parsed = json.loads(cfg.read_text(encoding="utf-8"))
            hour = parsed.get(key)
            if type(hour) is int and 0 <= hour <= 23:
                return hour
        except (OSError, ValueError, AttributeError):
            pass
    return None


def _collect_entries(
    data_dir: Path,
    *,
    include_audio: bool,
    include_models: bool,
) -> list[tuple[str, Path, str, int]]:
    """Collect (rel_posix, abs_path, kind, estimated_size) for export."""
    root = data_dir.resolve()
    entries: list[tuple[str, Path, str, int]] = []
    for dirpath, dirnames, filenames in os.walk(root, topdown=True, followlinks=False):
        current = Path(dirpath)
        rel_dir = "" if current == root else current.relative_to(root).as_posix()
        kept_dirs: list[str] = []
        for dname in sorted(dirnames):
            child_rel = f"{rel_dir}/{dname}" if rel_dir else dname
            child_path = current / dname
            if child_path.is_symlink():
                target = os.readlink(child_path)
                if not _is_excluded_dir(
                    child_rel, include_audio=include_audio, include_models=include_models
                ) and _is_safe_internal_symlink(rel_dir, target, current, root):
                    entries.append((child_rel, child_path, "symlink", 0))
                continue
            if not _is_excluded_dir(child_rel, include_audio=include_audio, include_models=include_models):
                kept_dirs.append(dname)
        dirnames[:] = kept_dirs

        # Visit base database files before any -wal/-shm/-journal sidecars regardless of filename casing.
        for fname in sorted(filenames, key=lambda n: (_sqlite_sidecar_base(n) is not None, n)):
            rel = f"{rel_dir}/{fname}" if rel_dir else fname
            if _is_excluded_file(rel):
                continue
            fpath = current / fname
            try:
                st = os.lstat(fpath)
            except OSError:
                continue
            if stat.S_ISLNK(st.st_mode):
                target = os.readlink(fpath)
                if _is_safe_internal_symlink(rel_dir, target, current, root):
                    entries.append((rel, fpath, "symlink", 0))
                continue
            if not stat.S_ISREG(st.st_mode):
                continue
            est_size = st.st_size
            kind = "file"
            if est_size > 0 and fname.lower().endswith(SQLITE_CANDIDATE_SUFFIXES):
                kind = "sqlite"
                if not _is_user_content_path(rel):
                    try:
                        wal_st = os.lstat(str(fpath) + "-wal")
                        if stat.S_ISREG(wal_st.st_mode):
                            est_size += wal_st.st_size
                    except OSError:
                        pass
            entries.append((rel, fpath, kind, est_size))
    return entries


def estimate_export(data_dir: Path) -> dict[str, Any]:
    """Estimate export sizes for core data, audio recordings, and local speech models."""
    root = data_dir.expanduser().resolve()
    if not (root / "connection.json").is_file():
        raise MigrationError("尚未初始化 MoMo 数据目录，无法导出。")
    all_entries = _collect_entries(root, include_audio=True, include_models=True)
    audio_bytes = 0
    models_bytes = 0
    core_bytes = 0
    for rel, _, _, size in all_entries:
        if rel == "context/audio" or rel.startswith("context/audio/"):
            audio_bytes += size
        elif rel == "models" or rel.startswith("models/"):
            models_bytes += size
        else:
            core_bytes += size
    return {
        "total_files": len(all_entries),
        "total_bytes": core_bytes + audio_bytes + models_bytes,
        "core_bytes": core_bytes,
        "audio_bytes": audio_bytes,
        "models_bytes": models_bytes,
    }


def _snapshot_sqlite(source_path: Path, dest_path: Path, rel_posix: str) -> bool:
    """Create a standalone SQLite snapshot merging WAL.

    Returns True on SQLite backup success; returns False when the file is not a valid
    SQLite database (or is a corrupt user fixture under workspace/memories) so caller
    streams it untouched as a regular file.
    """
    if dest_path.exists():
        dest_path.unlink()
    fd = os.open(dest_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    os.close(fd)
    uri = source_path.resolve().as_uri()
    chk: sqlite3.Connection | None = None
    src: sqlite3.Connection | None = None
    dst: sqlite3.Connection | None = None
    try:
        # Validate read-only/immutable first so sqlite3 never touches non-SQLite files or siblings.
        chk = sqlite3.connect(f"{uri}?mode=ro&immutable=1", uri=True)
        chk.execute("SELECT 1 FROM sqlite_master LIMIT 1").fetchone()
        chk.close()
        chk = None
        # Open rw (without CREATE) so cleanly closed WAL DBs leave no stray -wal/-shm and hot journals recover.
        src = sqlite3.connect(f"{uri}?mode=rw", uri=True, timeout=30.0)
        dst = sqlite3.connect(str(dest_path))
        src.backup(dst, pages=256, sleep=0.01)
        return True
    except sqlite3.Error as exc:
        if dest_path.exists():
            dest_path.unlink()
        msg = str(exc).lower()
        if isinstance(exc, sqlite3.DatabaseError) and (
            "not a database" in msg or (_is_user_content_path(rel_posix) and "locked" not in msg)
        ):
            return False
        raise MigrationError(f"无法快照数据库 {rel_posix}：{exc}") from exc
    finally:
        if chk is not None:
            chk.close()
        if dst is not None:
            dst.close()
        if src is not None:
            src.close()


class _HashingFileStream(io.RawIOBase):
    """Single-pass streaming reader that hashes bytes and reports incremental progress."""

    def __init__(
        self,
        fd: int,
        expected_size: int,
        on_chunk: Callable[[int], None] | None = None,
    ) -> None:
        self._fd = fd
        self._expected = expected_size
        self._remaining = expected_size
        self._hasher = hashlib.sha256()
        self._on_chunk = on_chunk
        self.bytes_read = 0

    def readable(self) -> bool:
        return True

    def read(self, size: int = -1) -> bytes:
        if self._remaining <= 0:
            return b""
        want = self._remaining if size is None or size < 0 else min(size, self._remaining)
        data = os.read(self._fd, want)
        if not data:
            raise OSError(errno.EIO, f"File shrank while exporting ({self.bytes_read} < {self._expected})")
        self._hasher.update(data)
        self._remaining -= len(data)
        self.bytes_read += len(data)
        if self._on_chunk is not None:
            self._on_chunk(len(data))
        return data

    def hexdigest(self) -> str:
        return self._hasher.hexdigest()

    def close(self) -> None:
        if self._fd >= 0:
            os.close(self._fd)
            self._fd = -1
        super().close()


def _check_free_space(target_dir: Path, required_bytes: int, label: str) -> None:
    probe = target_dir
    while not probe.exists() and probe != probe.parent:
        probe = probe.parent
    try:
        free = shutil.disk_usage(probe).free
    except OSError:
        return
    if free < required_bytes:
        need_gb = required_bytes / (1024**3)
        free_gb = free / (1024**3)
        raise MigrationError(
            f"{label}可用磁盘空间不足：需要约 {need_gb:.2f} GB，当前仅剩 {free_gb:.2f} GB。"
        )


def _add_json_member(tar: tarfile.TarFile, member_name: str, payload: dict[str, Any]) -> None:
    raw = (json.dumps(payload, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    info = tarfile.TarInfo(name=member_name)
    info.size = len(raw)
    info.mode = 0o600
    info.mtime = int(time.time())
    tar.addfile(info, io.BytesIO(raw))


def export_backup(
    data_dir: Path,
    output_path: Path,
    *,
    include_audio: bool = True,
    include_models: bool = True,
    app_version: str = "",
    day_start_hour: int | None = None,
    progress: ProgressCallback | None = None,
) -> dict[str, Any]:
    """Export MoMo Agent data into an unencrypted, integrity-checked .momobackup archive."""
    from momo_agent import read_connection

    root = data_dir.expanduser().resolve()
    dest = output_path.expanduser().resolve()
    if not root.is_dir() or not (root / "connection.json").is_file():
        raise MigrationError("尚未初始化 MoMo 数据目录，无法导出。")
    read_connection(root)
    if _is_within(dest, root):
        raise MigrationError("导出文件路径不能放在 MoMo 数据目录内部，请选择桌面、文稿或外接硬盘。")

    _emit(progress, {"phase": "scanning", "completed_bytes": 0, "total_bytes": 0, "completed_files": 0, "total_files": 0})
    entries = _collect_entries(root, include_audio=include_audio, include_models=include_models)
    total_files = len(entries)
    total_bytes = sum(size for _, _, _, size in entries)
    dest.parent.mkdir(parents=True, exist_ok=True)
    _check_free_space(dest.parent, total_bytes + EXPORT_HEADROOM_BYTES, "目标位置")

    provider, model_name = _read_model_summary(root)
    resolved_day_hour = day_start_hour if type(day_start_hour) is int and 0 <= day_start_hour <= 23 else _read_day_start_hour(root)
    exported_at = datetime.now(timezone.utc).isoformat(timespec="seconds")
    manifest = {
        "schema_version": SCHEMA_VERSION,
        "format": ARCHIVE_FORMAT,
        "encrypted": False,
        "exported_at": exported_at,
        "app_version": app_version or os.environ.get("MOMO_APP_VERSION", ""),
        "source_data_dir": str(root),
        "source_data_dir_raw": str(data_dir.expanduser()),
        "model_provider": provider,
        "model_name": model_name,
        "include_audio": bool(include_audio),
        "include_models": bool(include_models),
        "day_start_hour": resolved_day_hour,
        "estimated_files": total_files,
        "estimated_bytes": total_bytes,
    }

    partial = dest.with_name(f".{dest.name}.{os.getpid()}.{secrets.token_hex(4)}.partial")
    temp_dir = Path(tempfile.mkdtemp(prefix="momo-export-sqlite-"))
    os.chmod(temp_dir, 0o700)
    completed_bytes = 0
    completed_files = 0
    sqlite_count = 0
    last_emit = 0.0
    checksums: dict[str, dict[str, Any]] = {}
    snapshotted_dbs: set[str] = set()
    snapshotted_inodes: set[tuple[int, int]] = set()

    def _report(*, force: bool = False) -> None:
        nonlocal last_emit
        now = time.monotonic()
        if not force and (now - last_emit) < PROGRESS_MIN_INTERVAL_S:
            return
        last_emit = now
        _emit(progress, {
            "phase": "exporting",
            "completed_bytes": completed_bytes,
            "total_bytes": max(total_bytes, completed_bytes),
            "completed_files": completed_files,
            "total_files": max(total_files, completed_files),
        })

    prev_sigterm = signal.getsignal(signal.SIGTERM)

    def _handle_sigterm(_signum: int, _frame: Any) -> None:
        raise KeyboardInterrupt("Export cancelled")

    signal.signal(signal.SIGTERM, _handle_sigterm)
    partial_fd = -1
    try:
        partial_fd = os.open(partial, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(partial_fd, "wb") as raw_out:
            partial_fd = -1
            with tarfile.open(fileobj=raw_out, mode="w|", format=tarfile.PAX_FORMAT) as tar:
                _add_json_member(tar, MANIFEST_MEMBER, manifest)

                for rel, src_path, kind, est_size in entries:
                    if kind == "file":
                        sidecar_base = _sqlite_sidecar_base(rel)
                        if sidecar_base is not None:
                            is_snapshotted = sidecar_base in snapshotted_dbs
                            if not is_snapshotted:
                                base_name = sidecar_base.rsplit("/", 1)[-1]
                                try:
                                    base_st = os.lstat(src_path.with_name(base_name))
                                    is_snapshotted = (base_st.st_dev, base_st.st_ino) in snapshotted_inodes
                                except OSError:
                                    pass
                            if is_snapshotted:
                                total_files = max(completed_files, total_files - 1)
                                total_bytes = max(completed_bytes, total_bytes - est_size)
                                continue
                    member_name = DATA_PREFIX + rel
                    if kind == "symlink":
                        try:
                            link_target = os.readlink(src_path)
                            st = os.lstat(src_path)
                        except FileNotFoundError:
                            total_files = max(completed_files, total_files - 1)
                            continue
                        info = tarfile.TarInfo(name=member_name)
                        info.type = tarfile.SYMTYPE
                        info.linkname = link_target
                        info.mtime = int(st.st_mtime)
                        tar.addfile(info)
                        checksums[member_name] = {"kind": "symlink", "linkname": link_target}
                        completed_files += 1
                        _report()
                        continue

                    actual_kind = kind
                    snap_file = temp_dir / "snapshot.sqlite"
                    mode: int | None = None
                    mtime: int | None = None
                    if kind == "sqlite":
                        try:
                            st_orig = os.lstat(src_path)
                        except FileNotFoundError:
                            if rel in CRITICAL_REL_FILES:
                                raise MigrationError(f"关键文件缺失，无法导出：{rel}")
                            total_files = max(completed_files, total_files - 1)
                            total_bytes = max(completed_bytes, total_bytes - est_size)
                            continue
                        if _snapshot_sqlite(src_path, snap_file, rel):
                            sqlite_count += 1
                            snapshotted_dbs.add(rel)
                            snapshotted_inodes.add((st_orig.st_dev, st_orig.st_ino))
                            source_to_stream = snap_file
                            mode = stat.S_IMODE(st_orig.st_mode)
                            mtime = int(st_orig.st_mtime)
                        else:
                            actual_kind = "file"
                            source_to_stream = src_path
                    else:
                        source_to_stream = src_path

                    try:
                        try:
                            fd = os.open(source_to_stream, os.O_RDONLY | os.O_NOFOLLOW)
                        except FileNotFoundError:
                            if rel in CRITICAL_REL_FILES:
                                raise MigrationError(f"关键文件缺失，无法导出：{rel}")
                            total_files = max(completed_files, total_files - 1)
                            total_bytes = max(completed_bytes, total_bytes - est_size)
                            continue
                        try:
                            fst = os.fstat(fd)
                            file_size = fst.st_size
                            total_bytes = max(completed_bytes + file_size, total_bytes + file_size - est_size)
                            file_mode = mode if mode is not None else stat.S_IMODE(fst.st_mode)
                            file_mtime = mtime if mtime is not None else int(fst.st_mtime)
                            info = tarfile.TarInfo(name=member_name)
                            info.size = file_size
                            info.mode = file_mode
                            info.mtime = file_mtime

                            def _on_chunk(n: int) -> None:
                                nonlocal completed_bytes
                                completed_bytes += n
                                _report()

                            stream = _HashingFileStream(fd, file_size, on_chunk=_on_chunk)
                            fd = -1  # Ownership transferred to stream.
                            try:
                                tar.addfile(info, stream)
                                digest = stream.hexdigest()
                            finally:
                                stream.close()
                            checksums[member_name] = {
                                "kind": actual_kind,
                                "sha256": digest,
                                "size": file_size,
                                "mode": file_mode,
                            }
                        except OSError as exc:
                            if fd >= 0:
                                os.close(fd)
                            if exc.errno == errno.EIO and actual_kind == "file":
                                raise MigrationError(f"导出期间文件被修改，请稍后重试：{rel}") from exc
                            raise
                    finally:
                        if snap_file.exists():
                            snap_file.unlink()

                    completed_files += 1
                    _report()

                _emit(progress, {
                    "phase": "finalizing",
                    "completed_bytes": completed_bytes,
                    "total_bytes": max(total_bytes, completed_bytes),
                    "completed_files": completed_files,
                    "total_files": completed_files,
                })
                _add_json_member(tar, CHECKSUMS_MEMBER, {
                    "schema_version": SCHEMA_VERSION,
                    "total_files": completed_files,
                    "total_bytes": completed_bytes,
                    "entries": checksums,
                })

            raw_out.flush()
            os.fsync(raw_out.fileno())

        os.chmod(partial, 0o600)
        os.replace(partial, dest)
        archive_size = dest.stat().st_size
        _emit(progress, {
            "phase": "done",
            "completed_bytes": completed_bytes,
            "total_bytes": completed_bytes,
            "completed_files": completed_files,
            "total_files": completed_files,
        })
        return {
            "status": "exported",
            "path": str(dest),
            "archive_bytes": archive_size,
            "data_bytes": completed_bytes,
            "file_count": completed_files,
            "sqlite_count": sqlite_count,
            "include_audio": bool(include_audio),
            "include_models": bool(include_models),
            "exported_at": exported_at,
            "model_provider": provider,
            "model_name": model_name,
        }
    except BaseException:
        if partial_fd >= 0:
            os.close(partial_fd)
        if partial.exists():
            try:
                partial.unlink()
            except OSError:
                pass
        raise
    finally:
        signal.signal(signal.SIGTERM, prev_sigterm)
        shutil.rmtree(temp_dir, ignore_errors=True)


def inspect_backup(archive_path: Path) -> dict[str, Any]:
    """Read manifest metadata from the first tar entry without scanning the full archive."""
    src = archive_path.expanduser().resolve()
    if not src.is_file():
        raise MigrationError("找不到指定的迁移包文件。")
    archive_bytes = src.stat().st_size
    try:
        with tarfile.open(src, mode="r|") as tar:
            first = tar.next()
            if first is None or first.name != MANIFEST_MEMBER or not first.isfile():
                raise MigrationError("文件不是有效的 MoMo 迁移包（缺少 manifest.json）。")
            if first.size > MAX_MANIFEST_BYTES:
                raise MigrationError("迁移包清单体积异常，已拒绝读取。")
            reader = tar.extractfile(first)
            if reader is None:
                raise MigrationError("无法读取迁移包清单。")
            raw = reader.read(MAX_MANIFEST_BYTES + 1)
            if len(raw) > MAX_MANIFEST_BYTES:
                raise MigrationError("迁移包清单体积异常，已拒绝读取。")
    except tarfile.TarError as exc:
        raise MigrationError(f"无法解析迁移包文件：{exc}") from exc
    try:
        manifest = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise MigrationError("迁移包清单损坏，无法解析。") from exc
    if not isinstance(manifest, dict) or manifest.get("format") != ARCHIVE_FORMAT:
        raise MigrationError("文件不是有效的 MoMo 迁移包。")
    version = manifest.get("schema_version")
    if version != SCHEMA_VERSION:
        raise MigrationError(f"不支持的迁移包版本（schema_version={version}），请升级 MoMo Agent 后重试。")
    if manifest.get("encrypted"):
        raise MigrationError("当前版本不支持导入已加密的迁移包。")
    est_bytes = manifest.get("estimated_bytes", 0)
    if type(est_bytes) is not int or est_bytes < 0:
        raise MigrationError("迁移包清单中的体积字段非法。")
    return {**manifest, "path": str(src), "archive_bytes": archive_bytes}


def _validate_rel_path(member_name: str) -> str:
    if not member_name.startswith(DATA_PREFIX):
        raise MigrationError(f"迁移包包含非法条目：{member_name}")
    rel = member_name[len(DATA_PREFIX):]
    if not rel or rel.startswith("/") or "\\" in rel or "\x00" in rel:
        raise MigrationError(f"迁移包包含不安全路径：{member_name}")
    parts = rel.split("/")
    if any(p in ("", ".", "..") for p in parts):
        raise MigrationError(f"迁移包包含越界路径：{member_name}")
    if ":" in parts[0]:
        raise MigrationError(f"迁移包包含非法盘符路径：{member_name}")
    return rel


def _rewrite_json_paths(value: Any, old_prefixes: list[str], new_prefix: str) -> Any:
    if isinstance(value, str):
        for old_prefix in old_prefixes:
            if value == old_prefix:
                return new_prefix
            if value.startswith(old_prefix + "/"):
                return new_prefix + value[len(old_prefix):]
        return value
    if isinstance(value, list):
        return [_rewrite_json_paths(item, old_prefixes, new_prefix) for item in value]
    if isinstance(value, dict):
        return {k: _rewrite_json_paths(v, old_prefixes, new_prefix) for k, v in value.items()}
    return value


def _relocate_config_paths(staged: Path, source_prefixes: list[str], target_data_dir: str) -> int:
    """Update hardcoded absolute data-dir paths in config.yaml when migrating across usernames."""
    new_prefix = target_data_dir.rstrip("/")
    old_prefixes: list[str] = []
    for raw in source_prefixes:
        cleaned = raw.rstrip("/")
        if cleaned and cleaned != new_prefix and cleaned not in old_prefixes:
            old_prefixes.append(cleaned)
    # Longest prefix first so more-specific aliases match before shorter substrings.
    old_prefixes.sort(key=len, reverse=True)
    if not old_prefixes:
        return 0
    # Single-pass boundary-aware regex prevents double-prefixing (e.g. /var inside /private/var)
    # and matches both quoted values and unquoted bare YAML paths.
    yaml_pattern = re.compile(
        r'(?<=[\s:"\'=])(?:' + "|".join(re.escape(p) for p in old_prefixes) + r')(?=[/"\'\s]|$)'
    )
    rewritten = 0
    for rel in ("profile/config.yaml", "hermes/config.yaml"):
        cfg = staged / rel
        if not cfg.is_file() or cfg.is_symlink():
            continue
        try:
            raw = cfg.read_text(encoding="utf-8")
        except OSError:
            continue
        if not any(prefix in raw for prefix in old_prefixes):
            continue
        updated_text: str | None = None
        try:
            parsed = json.loads(raw)
        except json.JSONDecodeError:
            parsed = None
        if isinstance(parsed, dict):
            relocated = _rewrite_json_paths(parsed, old_prefixes, new_prefix)
            updated_text = json.dumps(relocated, ensure_ascii=False, indent=2) + "\n"
        else:
            candidate = yaml_pattern.sub(lambda _m: new_prefix, raw)
            if candidate != raw:
                updated_text = candidate
        if updated_text is not None and updated_text != raw:
            os.chmod(cfg, 0o600)
            fd = os.open(cfg, os.O_WRONLY | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(updated_text)
            os.chmod(cfg, 0o600)
            rewritten += 1
    return rewritten


def _clear_machine_local_bridge_sessions(staged: Path) -> int:
    """Drop machine-local AGY session pointers from imported superagent/bridge.sqlite."""
    db_path = staged / "superagent/bridge.sqlite"
    if not db_path.is_file() or db_path.is_symlink():
        return 0
    try:
        st = db_path.stat()
    except OSError:
        return 0
    if st.st_size == 0 or not _is_within(db_path.resolve(strict=False), staged.resolve()):
        return 0
    orig_mode = stat.S_IMODE(st.st_mode)
    if (orig_mode & 0o200) == 0:
        os.chmod(db_path, orig_mode | 0o600)
    placeholders = ",".join("?" for _ in EPHEMERAL_BRIDGE_META_KEYS)
    con: sqlite3.Connection | None = None
    try:
        con = sqlite3.connect(str(db_path), timeout=5.0)
        has_meta = con.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='meta'"
        ).fetchone()
        if has_meta is None:
            return 0
        with con:
            cur = con.execute(
                f"DELETE FROM meta WHERE key IN ({placeholders})",
                EPHEMERAL_BRIDGE_META_KEYS,
            )
            deleted = max(0, int(cur.rowcount or 0))
        if deleted > 0:
            try:
                con.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            except sqlite3.Error:
                pass
        return deleted
    except sqlite3.Error:
        return 0
    finally:
        if con is not None:
            con.close()


def _acquire_runtime_locks(data_dir: Path) -> list[Any]:
    """Fail fast if live MoMo Agent or Access Server processes still hold locks on data_dir."""
    handles: list[Any] = []
    for rel in ("runtime/agent.lock", "access/service.lock"):
        lock_path = data_dir / rel
        if not lock_path.is_file():
            continue
        fh = lock_path.open("r+b")
        try:
            fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            fh.close()
            for opened in handles:
                opened.close()
            raise MigrationError("MoMo 服务仍在运行，请先完全停止后再导入迁移包。") from exc
        handles.append(fh)
    return handles


def _enforce_private_permissions(staged: Path) -> None:
    os.chmod(staged, 0o700)
    for rel in PRIVATE_REL_FILES:
        target = staged / rel
        if target.is_file() and not target.is_symlink():
            os.chmod(target, 0o600)
    access_dir = staged / "access"
    if access_dir.is_dir():
        for relay_file in access_dir.glob("relay-*.json"):
            if relay_file.is_file() and not relay_file.is_symlink():
                os.chmod(relay_file, 0o600)


def _has_paired_devices(data_dir: Path) -> bool:
    db = data_dir / "access/devices.sqlite3"
    if not db.is_file():
        return False
    try:
        con = sqlite3.connect(f"{db.resolve().as_uri()}?mode=ro&immutable=1", uri=True)
        try:
            row = con.execute("SELECT 1 FROM devices WHERE state='approved' LIMIT 1").fetchone()
            return row is not None
        finally:
            con.close()
    except sqlite3.Error:
        return False


def _find_agy_binary() -> bool:
    try:
        from backends.agy.auth import find_agy_binary

        return find_agy_binary() is not None
    except Exception:
        return shutil.which("agy") is not None


def _assert_no_symlink_ancestors(path: Path, root: Path) -> None:
    resolved_root = root.resolve()
    cur = path.parent
    while cur != root and cur != cur.parent:
        if cur.is_symlink():
            raise MigrationError(f"迁移包试图通过符号链接目录写入：{path.name}")
        cur = cur.parent
    if not _is_within(path.parent.resolve(), resolved_root):
        raise MigrationError(f"迁移包路径越界：{path.name}")


def _verify_all_symlinks_stay_inside(root: Path, symlink_rel_paths: list[str]) -> None:
    resolved_root = root.resolve()
    for rel in symlink_rel_paths:
        link_path = root / rel
        if not link_path.is_symlink():
            raise MigrationError(f"符号链接校验异常：{rel}")
        if not _is_within(link_path.resolve(strict=False), resolved_root):
            raise MigrationError(f"迁移包包含越界符号链接：{rel}")


def _verify_checksums(
    actual_entries: dict[str, dict[str, Any]],
    checksums_manifest: Any,
) -> None:
    if not isinstance(checksums_manifest, dict) or not isinstance(checksums_manifest.get("entries"), dict):
        raise MigrationError("迁移包不完整（缺少校验表 checksums.json），导入已中止且未改动现有数据。")
    expected_entries: dict[str, Any] = checksums_manifest["entries"]
    if set(actual_entries.keys()) != set(expected_entries.keys()):
        raise MigrationError("迁移包文件清单与校验表不一致，导入已中止且未改动现有数据。")

    for member_name, expected in expected_entries.items():
        if not isinstance(expected, dict):
            raise MigrationError(f"迁移包校验项格式非法：{member_name}")
        actual = actual_entries[member_name]
        expected_kind = expected.get("kind")
        if expected_kind == "symlink":
            expected_link = expected.get("linkname")
            if (
                actual.get("kind") != "symlink"
                or not isinstance(expected_link, str)
                or actual.get("linkname") != expected_link
            ):
                raise MigrationError(f"符号链接校验失败：{member_name}")
        elif expected_kind in ("file", "sqlite"):
            expected_size = expected.get("size")
            expected_sha = expected.get("sha256")
            if (
                actual.get("kind") != "file"
                or type(expected_size) is not int
                or expected_size < 0
                or not isinstance(expected_sha, str)
                or len(expected_sha) != 64
                or actual.get("size") != expected_size
                or actual.get("sha256") != expected_sha
            ):
                raise MigrationError(f"文件完整性校验失败：{member_name}")
        else:
            raise MigrationError(f"迁移包校验项类型不受支持：{member_name}")


def import_backup(
    data_dir: Path,
    archive_path: Path,
    *,
    progress: ProgressCallback | None = None,
) -> dict[str, Any]:
    """Validate, verify SHA-256 checksums, relocate paths, and atomically import a .momobackup."""
    from momo_agent import read_connection

    target = data_dir.expanduser().resolve()
    src = archive_path.expanduser().resolve()
    if _is_within(src, target):
        raise MigrationError("迁移包文件位于目标数据目录内部，请先将其移到外部位置再导入。")

    _emit(progress, {"phase": "validating", "completed_bytes": 0, "total_bytes": 0, "completed_files": 0, "total_files": 0})
    manifest = inspect_backup(src)
    total_bytes = int(manifest.get("estimated_bytes") or 0)
    archive_bytes = int(manifest.get("archive_bytes") or 0)
    total_files = int(manifest.get("estimated_files") or 0)
    target.parent.mkdir(parents=True, exist_ok=True)
    # Use max(estimated_bytes, archive_bytes) so a tampered manifest cannot bypass the free-space guard.
    _check_free_space(target.parent, max(total_bytes, archive_bytes) + IMPORT_HEADROOM_BYTES, "目标磁盘")

    locks = _acquire_runtime_locks(target)
    staged = target.parent / f".{target.name}.importing.{os.getpid()}.{secrets.token_hex(4)}"
    staged.mkdir(mode=0o700)
    os.chmod(staged, 0o700)

    prev_sigterm = signal.getsignal(signal.SIGTERM)

    def _handle_sigterm(_signum: int, _frame: Any) -> None:
        raise KeyboardInterrupt("Import cancelled")

    signal.signal(signal.SIGTERM, _handle_sigterm)
    swapped = False
    try:
        seen_members: set[str] = set()
        actual_entries: dict[str, dict[str, Any]] = {}
        extracted_symlinks: list[str] = []
        checksums_manifest: Any = None
        completed_bytes = 0
        completed_files = 0
        last_emit = 0.0

        def _report() -> None:
            nonlocal last_emit
            now = time.monotonic()
            if (now - last_emit) < PROGRESS_MIN_INTERVAL_S:
                return
            last_emit = now
            _emit(progress, {
                "phase": "extracting",
                "completed_bytes": completed_bytes,
                "total_bytes": max(total_bytes, completed_bytes),
                "completed_files": completed_files,
                "total_files": max(total_files, completed_files),
            })

        try:
            with tarfile.open(src, mode="r|") as tar:
                for member in tar:
                    name = member.name
                    if name in seen_members:
                        raise MigrationError(f"迁移包存在重复条目，已拒绝导入：{name}")
                    seen_members.add(name)

                    if name == MANIFEST_MEMBER:
                        if not member.isfile():
                            raise MigrationError("迁移包清单格式非法。")
                        continue

                    if name == CHECKSUMS_MEMBER:
                        if not member.isfile():
                            raise MigrationError("迁移包校验文件格式非法。")
                        if member.size > MAX_CHECKSUMS_BYTES:
                            raise MigrationError("迁移包校验文件体积异常，已拒绝导入。")
                        reader = tar.extractfile(member)
                        if reader is None:
                            raise MigrationError("无法读取迁移包校验文件。")
                        raw_checksums = reader.read(MAX_CHECKSUMS_BYTES + 1)
                        if len(raw_checksums) > MAX_CHECKSUMS_BYTES:
                            raise MigrationError("迁移包校验文件体积异常，已拒绝导入。")
                        checksums_manifest = json.loads(raw_checksums.decode("utf-8"))
                        continue

                    rel = _validate_rel_path(name)
                    out_path = staged / rel
                    if not _is_within(out_path, staged):
                        raise MigrationError(f"迁移包路径越界：{name}")

                    if member.isdir():
                        _assert_no_symlink_ancestors(out_path, staged)
                        out_path.mkdir(parents=True, exist_ok=True)
                        continue

                    if member.islnk() or member.isdev() or member.isfifo():
                        raise MigrationError(f"迁移包包含不支持的文件类型：{name}")

                    if member.issym():
                        link_target = member.linkname
                        if not link_target or os.path.isabs(link_target) or "\x00" in link_target:
                            raise MigrationError(f"迁移包包含不安全符号链接：{name}")
                        _assert_no_symlink_ancestors(out_path, staged)
                        out_path.parent.mkdir(parents=True, exist_ok=True)
                        resolved_target = (out_path.parent.resolve() / link_target).resolve(strict=False)
                        if not _is_within(resolved_target, staged.resolve()):
                            raise MigrationError(f"迁移包包含越界符号链接：{name}")
                        os.symlink(link_target, out_path)
                        extracted_symlinks.append(rel)
                        actual_entries[name] = {"kind": "symlink", "linkname": link_target}
                        completed_files += 1
                        _report()
                        continue

                    if not member.isfile():
                        raise MigrationError(f"迁移包包含不支持的条目类型：{name}")

                    _assert_no_symlink_ancestors(out_path, staged)
                    out_path.parent.mkdir(parents=True, exist_ok=True)
                    reader = tar.extractfile(member)
                    if reader is None:
                        raise MigrationError(f"无法提取迁移包内容：{name}")
                    file_mode = stat.S_IMODE(member.mode) & 0o777
                    if file_mode == 0:
                        file_mode = 0o600
                    hasher = hashlib.sha256()
                    written = 0
                    fd = os.open(out_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, file_mode)
                    try:
                        with os.fdopen(fd, "wb") as dst_fh:
                            fd = -1
                            while True:
                                chunk = reader.read(STREAM_CHUNK_BYTES)
                                if not chunk:
                                    break
                                dst_fh.write(chunk)
                                hasher.update(chunk)
                                written += len(chunk)
                                completed_bytes += len(chunk)
                                _report()
                    finally:
                        if fd >= 0:
                            os.close(fd)
                    os.chmod(out_path, file_mode)
                    if member.mtime:
                        try:
                            os.utime(out_path, (member.mtime, member.mtime))
                        except (OSError, OverflowError, ValueError):
                            pass
                    actual_entries[name] = {"kind": "file", "sha256": hasher.hexdigest(), "size": written}
                    completed_files += 1
                    _report()
        except (tarfile.TarError, json.JSONDecodeError, UnicodeDecodeError) as exc:
            raise MigrationError(f"迁移包损坏或不完整：{exc}") from exc
        except (FileExistsError, IsADirectoryError, NotADirectoryError) as exc:
            raise MigrationError("迁移包包含大小写或路径冲突的条目，导入已中止且未改动现有数据。") from exc

        if extracted_symlinks:
            _verify_all_symlinks_stay_inside(staged, extracted_symlinks)
        _verify_checksums(actual_entries, checksums_manifest)

        _emit(progress, {
            "phase": "relocating",
            "completed_bytes": completed_bytes,
            "total_bytes": max(total_bytes, completed_bytes),
            "completed_files": completed_files,
            "total_files": completed_files,
        })
        rewritten_configs = _relocate_config_paths(
            staged,
            [str(manifest.get("source_data_dir") or ""), str(manifest.get("source_data_dir_raw") or "")],
            str(target),
        )
        _clear_machine_local_bridge_sessions(staged)
        _enforce_private_permissions(staged)
        try:
            read_connection(staged)
        except Exception as exc:
            raise MigrationError(f"迁移包缺少有效的 MoMo 身份配置：{exc}") from exc

        # Atomic swap with automatic rollback if replacing target fails.
        backup_path: Path | None = None
        if target.exists():
            if any(target.iterdir()):
                stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
                backup_path = target.parent / f"{target.name}.backup-before-import-{stamp}"
                suffix = 1
                while backup_path.exists():
                    backup_path = target.parent / f"{target.name}.backup-before-import-{stamp}-{suffix}"
                    suffix += 1
                os.replace(target, backup_path)
            else:
                target.rmdir()
        try:
            os.replace(staged, target)
            swapped = True
        except BaseException:
            if backup_path is not None and backup_path.exists() and not target.exists():
                try:
                    os.replace(backup_path, target)
                except OSError:
                    pass
            raise

        provider, model_name = _read_model_summary(target)
        restored_day_hour = manifest.get("day_start_hour")
        if type(restored_day_hour) is not int or not (0 <= restored_day_hour <= 23):
            restored_day_hour = _read_day_start_hour(target)
        _emit(progress, {
            "phase": "done",
            "completed_bytes": completed_bytes,
            "total_bytes": completed_bytes,
            "completed_files": completed_files,
            "total_files": completed_files,
        })
        return {
            "status": "imported",
            "data_dir": str(target),
            "restored_files": completed_files,
            "restored_bytes": completed_bytes,
            "rewritten_configs": rewritten_configs,
            "backup_path": str(backup_path) if backup_path is not None else None,
            "model_provider": provider,
            "model_name": model_name,
            "day_start_hour": restored_day_hour,
            "has_paired_devices": _has_paired_devices(target),
            "has_tailscale_state": (target / "tailscale/tailscaled.state").is_file(),
            "agy_binary_found": _find_agy_binary() if provider in ("agy", "antigravity") else None,
            "include_audio": bool(manifest.get("include_audio", True)),
            "include_models": bool(manifest.get("include_models", True)),
            "exported_at": str(manifest.get("exported_at") or ""),
        }
    finally:
        signal.signal(signal.SIGTERM, prev_sigterm)
        for fh in locks:
            try:
                fh.close()
            except OSError:
                pass
        if not swapped and staged.exists():
            shutil.rmtree(staged, ignore_errors=True)

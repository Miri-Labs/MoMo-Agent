"""Durable product inbox, visible messages, completion receipts and notification outbox."""
import base64, hashlib, io, json, math, os, re, shutil, sqlite3, struct, subprocess, sys, tempfile, threading, time, uuid
from collections.abc import Iterator
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any
from aiohttp import web
from conversation_events import ConversationEvents
from momo_choices_parser import (
    CONFIRM_PREFIX_LITERAL as _CONFIRM_PREFIX_LITERAL,
    SUPPORTED_MESSAGE_REACTIONS,
    extract_momo_choices_blocks as _parse_momo_choices_blocks,
    is_action_confirm_card_key as _is_action_confirm_card_key,
    is_action_confirm_text as _is_action_confirm_text,
    redact_grant_tokens as _redact_grant_tokens,
    sanitize_prompt_grant_text as _sanitize_prompt_grant_text,
    strip_momo_choices_blocks as _strip_momo_choices_blocks,
    value_contains_action_confirm as _value_contains_action_confirm,
)


class ConversationConflictError(Exception):
    def __init__(self, code: str, message: str | None = None) -> None:
        self.code = str(code or "conflict")
        super().__init__(message or self.code)


_DELIVERABLE_DOC_TYPES = {
    '.html': 'text/html', '.htm': 'text/html', '.md': 'text/markdown', '.markdown': 'text/markdown',
    '.csv': 'text/csv', '.json': 'application/json', '.txt': 'text/plain', '.tsv': 'text/tab-separated-values',
}
_DELIVERABLE_IMAGE_TYPES = {
    '.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.webp': 'image/webp',
    '.gif': 'image/gif', '.heic': 'image/heic', '.heif': 'image/heif', '.avif': 'image/avif',
}
_DELIVERABLE_BINARY_TYPES = {
    '.pdf': 'application/pdf', '.docx': 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    '.xlsx': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    '.pptx': 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    '.zip': 'application/zip', '.mp3': 'audio/mpeg', '.m4a': 'audio/mp4', '.wav': 'audio/wav',
    '.mp4': 'video/mp4', '.mov': 'video/quicktime', '.m4v': 'video/x-m4v', '.webm': 'video/webm',
}
_AUTO_SCAN_PRIORITY = {'.html': 0, '.htm': 0, '.md': 1, '.markdown': 1, '.csv': 2, '.png': 3, '.jpg': 3, '.jpeg': 3}
_DELIVERABLE_EXTENSIONS = _DELIVERABLE_DOC_TYPES.keys() | _DELIVERABLE_IMAGE_TYPES.keys() | _DELIVERABLE_BINARY_TYPES.keys()
_EXPLICIT_ONLY = _DELIVERABLE_EXTENSIONS - _AUTO_SCAN_PRIORITY.keys() - {'.json', '.txt'}
_MESSAGE_PAGE_BYTES = 6 * 1024 * 1024
_DELIVERABLE_WIRE_BYTES = _MESSAGE_PAGE_BYTES - 256 * 1024
_INLINE_FILE_BYTES = 4 * 1024 * 1024
_BINARY_FILE_BYTES = _IMAGE_FILE_BYTES = 50 * 1024 * 1024
_MESSAGE_TOTAL_ATTACHMENT_BYTES = 100 * 1024 * 1024
_STORY_PRESENTATION_META = re.compile(
    r"""<meta\b[^>]*name\s*=\s*["']?momo-presentation["']?[^>]*content\s*=\s*["']?story["']?"""
    r"""|<meta\b[^>]*content\s*=\s*["']?story["']?[^>]*name\s*=\s*["']?momo-presentation["']?""",
    re.IGNORECASE,
)
_IGNORED_FILENAMES = frozenset({'memory.md', 'user.md', 'package.json', 'pnpm-lock.yaml', 'package-lock.json',
                                'tsconfig.json', 'cordis.yml', 'cordis.patch.yml', 'pnpm-workspace.yaml'})
_IGNORED_DIRNAMES = frozenset({'.git', 'node_modules', '__pycache__', '.venv', 'venv', 'attachments'})
_PATH_START = r"(?<![\w/$:.%?&=#~+-])"
_WORKSPACE_VAR = '$DSH_SUPERAGENT_MOMO_WORKSPACE'
_INLINE_CODE = re.compile(r"`([^`\r\n]+)`")
_DELIVERY_PREFIX = r" {0,3}(?:(?:[-*+]|\d+[.)])[ \t]+)?附件[ \t]*[：:]"
_DELIVERY_START = re.compile(_DELIVERY_PREFIX)
_DELIVERY_LINE = re.compile(_DELIVERY_PREFIX + r"[ \t]*(?:`([^`\r\n]+)`|\[[^\[\]\r\n]+\]\((?:<([^<>\r\n]+)>|([^\s()<>]+))\))[ \t]*")
_FENCE = re.compile(r"^ {0,3}(`{3,}|~{3,})(.*)$")
_REPLY_MARKDOWN_LINK_RE = re.compile(r"\[([^\[\]\n]+)\]\((?:https?://|momoagent://)[^)\s]+\)")
_REPLY_SOURCE_URL_RE = re.compile(r"momoagent://source/[^\s<>\"'`，。；！？、（）【】\[\]()]+", re.IGNORECASE)
_FEEDBACK_CONTEXT_MAX_CHARS = 400
_FEEDBACK_SINCE_DEFAULT_LIMIT = 500
_FEEDBACK_SINCE_MAX_LIMIT = 1000
_CONVERSATION_SCHEMA_LOCK = threading.Lock()
_CONVERSATION_SCHEMA_READY_KEYS: set[tuple[str, int, int]] = set()
_CHAT_FEEDBACK_SCHEMA_LOCK = threading.Lock()
_CHAT_FEEDBACK_SCHEMA_READY_KEYS: set[tuple[str, int, int]] = set()

_CHAT_FEEDBACK_SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS chat_feedback_events(
    seq INTEGER PRIMARY KEY AUTOINCREMENT, operation_id TEXT UNIQUE NOT NULL, event_type TEXT NOT NULL,
    message_id TEXT NOT NULL, card_key TEXT NOT NULL DEFAULT '', disposition TEXT NOT NULL DEFAULT '',
    payload_json TEXT NOT NULL, context_json TEXT NOT NULL, device_id TEXT NOT NULL DEFAULT 'local',
    created_at REAL NOT NULL, distilled_at REAL);
CREATE INDEX IF NOT EXISTS chat_feedback_events_undistilled ON chat_feedback_events(distilled_at, seq) WHERE distilled_at IS NULL;
CREATE INDEX IF NOT EXISTS chat_feedback_events_msg ON chat_feedback_events(message_id, seq);
CREATE INDEX IF NOT EXISTS chat_feedback_events_created ON chat_feedback_events(created_at, seq);
CREATE INDEX IF NOT EXISTS chat_feedback_events_cleared_created ON chat_feedback_events(event_type, created_at, message_id) WHERE event_type='reaction_cleared';
CREATE TABLE IF NOT EXISTS chat_message_reactions(message_id TEXT PRIMARY KEY, reaction TEXT NOT NULL, operation_id TEXT NOT NULL, updated_at REAL NOT NULL);
CREATE INDEX IF NOT EXISTS chat_message_reactions_updated ON chat_message_reactions(updated_at, message_id, reaction);
CREATE TABLE IF NOT EXISTS chat_choice_states(
    message_id TEXT NOT NULL, card_key TEXT NOT NULL, card_id TEXT, disposition TEXT NOT NULL, status TEXT NOT NULL,
    selected_json TEXT NOT NULL, reason TEXT NOT NULL DEFAULT '', reply_message_id TEXT, reply_op TEXT,
    reply_text TEXT NOT NULL DEFAULT '', send_reply INTEGER NOT NULL DEFAULT 0, operation_id TEXT NOT NULL,
    updated_at REAL NOT NULL, PRIMARY KEY (message_id, card_key));
CREATE INDEX IF NOT EXISTS chat_choice_states_updated ON chat_choice_states(updated_at, message_id, card_key);
CREATE INDEX IF NOT EXISTS chat_choice_states_op ON chat_choice_states(operation_id);
CREATE TABLE IF NOT EXISTS feedback_distill_runs(id TEXT PRIMARY KEY, through_seq INTEGER NOT NULL, event_count INTEGER NOT NULL, status TEXT NOT NULL, summary_json TEXT NOT NULL, created_at REAL NOT NULL);
CREATE INDEX IF NOT EXISTS feedback_distill_runs_created ON feedback_distill_runs(created_at DESC);
CREATE TABLE IF NOT EXISTS feedback_revoked_rules(signature TEXT PRIMARY KEY, rule_text TEXT NOT NULL, target_file TEXT NOT NULL, revoked_at REAL NOT NULL);
CREATE TABLE IF NOT EXISTS feedback_preference_proposals(
    id TEXT PRIMARY KEY, rule_text TEXT NOT NULL, target_file TEXT NOT NULL, category TEXT NOT NULL, source_tag TEXT NOT NULL,
    evidence_quote TEXT NOT NULL, signature TEXT NOT NULL, status TEXT NOT NULL, source_priority INTEGER NOT NULL DEFAULT 40,
    bucket_topic TEXT NOT NULL DEFAULT '', evidence_seqs_json TEXT NOT NULL DEFAULT '{}', created_at REAL NOT NULL, decided_at REAL);
CREATE INDEX IF NOT EXISTS feedback_proposals_status_created ON feedback_preference_proposals(status, created_at DESC);
CREATE INDEX IF NOT EXISTS feedback_proposals_signature ON feedback_preference_proposals(signature);
CREATE TABLE IF NOT EXISTS feedback_learned_rules(
    id TEXT PRIMARY KEY, signature TEXT UNIQUE NOT NULL, rule_text TEXT NOT NULL, target_file TEXT NOT NULL, category TEXT NOT NULL,
    status TEXT NOT NULL, source_tag TEXT NOT NULL, evidence_quote TEXT NOT NULL, hit_count INTEGER NOT NULL DEFAULT 1,
    distinct_days INTEGER NOT NULL DEFAULT 1, last_evidenced_at REAL NOT NULL, user_edited INTEGER NOT NULL DEFAULT 0,
    source_priority INTEGER NOT NULL DEFAULT 20, evidence_seqs_json TEXT NOT NULL DEFAULT '{}', bucket_topic TEXT NOT NULL DEFAULT '',
    created_at REAL NOT NULL, updated_at REAL NOT NULL);
CREATE INDEX IF NOT EXISTS feedback_learned_rules_status_updated ON feedback_learned_rules(status, updated_at DESC);
CREATE INDEX IF NOT EXISTS feedback_learned_rules_target_status ON feedback_learned_rules(target_file, status);
"""


def _compact_json(value) -> str:
    return json.dumps(value, ensure_ascii=False, separators=(',', ':'))


def _json_dict(raw) -> dict:
    if not raw:
        return {}
    try:
        parsed = json.loads(raw)
        return parsed if isinstance(parsed, dict) else {}
    except (ValueError, TypeError):
        return {}


def _conv_db_identity(db_path: Path) -> tuple[str, int, int] | None:
    try:
        st = os.stat(db_path)
        return (str(db_path.resolve()), st.st_dev, st.st_ino) if st.st_size > 0 else None
    except OSError:
        return None


def _resolve_conn_db_identity(db: sqlite3.Connection, db_path: str | Path | None = None) -> tuple[str, int, int] | None:
    if db_path is not None:
        return _conv_db_identity(Path(db_path))
    try:
        for row in db.execute("PRAGMA database_list").fetchall():
            if str(row[1]) == "main":
                fp = str(row[2] or "").strip()
                return _conv_db_identity(Path(fp)) if fp else None
    except sqlite3.Error:
        pass
    return None


def _ensure_columns(db: sqlite3.Connection, migrations: tuple[tuple[str, str, str], ...]) -> None:
    existing: dict[str, set[str]] = {}
    for table, col, decl in migrations:
        if table not in existing:
            existing[table] = {r[1] for r in db.execute(f"PRAGMA table_info({table})")}
        if col not in existing[table]:
            db.execute(f"ALTER TABLE {table} ADD COLUMN {col} {decl}")
            existing[table].add(col)


def _compact_reply_excerpt(text: str | None, *, strip_choices: bool = True, limit: int = 200) -> str:
    raw = str(text or "").replace("\r\n", "\n")
    if strip_choices:
        raw = _strip_momo_choices_blocks(raw)
    raw = _REPLY_SOURCE_URL_RE.sub("", _REPLY_MARKDOWN_LINK_RE.sub(r"\1", _sanitize_prompt_grant_text(raw)))
    compact = " ".join(raw.split()).strip()
    return compact if len(compact) <= limit else compact[: max(1, limit - 1)].rstrip() + "…"


def _sanitize_reply_prompt_body(text: str | None, *, strip_choices: bool = True, limit: int = 1200) -> str:
    raw = str(text or "").replace("\r\n", "\n").replace("\r", "\n")
    if strip_choices:
        raw = _strip_momo_choices_blocks(raw)
    return _redact_grant_tokens(raw).replace(_CONFIRM_PREFIX_LITERAL, "").strip()[:limit].strip()


def _compact_excerpt(text: str | None, *, strip_choices: bool = False, limit: int = _FEEDBACK_CONTEXT_MAX_CHARS) -> str:
    raw = _strip_momo_choices_blocks(str(text or "")) if strip_choices else str(text or "")
    return " ".join(_redact_grant_tokens(raw).split()).strip()[:limit]


def _classify_message_origin(run_id: str | None, source_key: str | None) -> str:
    rid, skey = str(run_id or ""), str(source_key or "")
    if skey.startswith("dream-briefing:"):
        return "briefing"
    if skey.startswith("speaker-proposal:"):
        return "speaker_proposal"
    if rid.startswith("run_proactive_") or (skey.startswith("superagent:") and not rid.startswith("run_momo_")):
        return "proactive"
    return "chat"


def _resolve_server_card_kind(
    message_content: str | None, *, card_key: str, card_id: str | None, client_kind: str,
    reply_text: str = "", selected_labels=(), unselected_labels=(), card_title: str = "",
) -> str:
    if client_kind == "action_confirm" or _is_action_confirm_card_key(card_key, card_id) or any(
        _is_action_confirm_text(v) for v in (reply_text, card_title, *selected_labels, *unselected_labels)
    ):
        return "action_confirm"
    has_confirm = False
    for idx, spec in enumerate(_parse_momo_choices_blocks(message_content)):
        kind = str(spec.get("kind") or "").strip().lower()
        eid = str(spec.get("id") or spec.get("card_id") or spec.get("cardID") or "").strip()
        is_conf = kind == "action_confirm" or _is_action_confirm_card_key(eid) or _value_contains_action_confirm(spec)
        has_confirm = has_confirm or is_conf
        if (eid or f"card-{idx}") == card_key or (card_id and eid and eid == card_id):
            return "action_confirm" if is_conf else (kind if kind in ("decision", "choice") else client_kind)
    return "action_confirm" if (has_confirm or _is_action_confirm_text(message_content)) else client_kind


def _classify_response_shape(content: str | None) -> str:
    stripped = _strip_momo_choices_blocks(str(content or "")).strip()
    if not stripped:
        return "concise"
    if "```" in stripped:
        return "code_block"
    lines = [ln.strip() for ln in stripped.splitlines() if ln.strip()]
    if any(ln.startswith("|") and "|" in ln[1:] for ln in lines) and any(re.match(r"^\|?[\s:-]+\|[\s|:-]+$", ln) for ln in lines):
        return "table"
    if sum(1 for ln in lines if re.match(r"^(?:[-*+•]|\d+[.)])\s+", ln)) >= 2:
        return "checklist"
    if any(ln.startswith(("# ", "## ", "### ")) for ln in lines):
        return "structured"
    return "detailed" if len(stripped) >= 260 else "concise"


def ensure_chat_feedback_schema(db: sqlite3.Connection, *, db_path: str | Path | None = None) -> None:
    ident = _resolve_conn_db_identity(db, db_path)
    if ident is not None:
        with _CHAT_FEEDBACK_SCHEMA_LOCK:
            if ident in _CHAT_FEEDBACK_SCHEMA_READY_KEYS:
                return
    db.executescript(_CHAT_FEEDBACK_SCHEMA_SQL)
    _ensure_columns(db, (
        ("chat_choice_states", "reply_op", "TEXT"),
        ("chat_choice_states", "reply_text", "TEXT NOT NULL DEFAULT ''"),
        ("chat_choice_states", "send_reply", "INTEGER NOT NULL DEFAULT 0"),
        ("feedback_preference_proposals", "source_priority", "INTEGER NOT NULL DEFAULT 40"),
        ("feedback_preference_proposals", "bucket_topic", "TEXT NOT NULL DEFAULT ''"),
        ("feedback_preference_proposals", "bucket_direction", "TEXT NOT NULL DEFAULT ''"),
        ("feedback_preference_proposals", "evidence_seqs_json", "TEXT NOT NULL DEFAULT '{}'"),
        ("feedback_learned_rules", "source_priority", "INTEGER NOT NULL DEFAULT 20"),
        ("feedback_learned_rules", "evidence_seqs_json", "TEXT NOT NULL DEFAULT '{}'"),
        ("feedback_learned_rules", "bucket_topic", "TEXT NOT NULL DEFAULT ''"),
        ("feedback_learned_rules", "bucket_direction", "TEXT NOT NULL DEFAULT ''"),
    ))
    if (final_ident := _resolve_conn_db_identity(db, db_path)) is not None:
        with _CHAT_FEEDBACK_SCHEMA_LOCK:
            if len(_CHAT_FEEDBACK_SCHEMA_READY_KEYS) >= 256:
                _CHAT_FEEDBACK_SCHEMA_READY_KEYS.clear()
            _CHAT_FEEDBACK_SCHEMA_READY_KEYS.add(final_ident)


def _reply_lines(text: str) -> Iterator[tuple[str, bool]]:
    fence = None
    for line in text.splitlines():
        m = _FENCE.match(line)
        if fence:
            if m and m[1][0] == fence[0] and len(m[1]) >= len(fence) and not m[2].strip():
                fence = None
            yield line, False
        elif m:
            fence = m[1]
            yield line, False
        else:
            yield line, True


def strip_delivery_directives(text: str) -> str:
    return '\n'.join(line for line, prose in _reply_lines(text) if not (prose and _DELIVERY_START.match(line))).strip()


def _strip_path_punctuation(raw: str) -> str:
    return raw.strip().rstrip(".,;:!?)>]}\"'`，。；：！？）》】")


def _store_deliverable_asset(asset_directory: Path, payload: bytes) -> str:
    digest = hashlib.sha256(payload).hexdigest()
    asset_directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    target = asset_directory / digest
    if target.is_file() and not target.is_symlink():
        return digest
    fd, tmp = tempfile.mkstemp(prefix=".asset-", dir=asset_directory)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "wb") as h:
            h.write(payload)
        os.replace(tmp, target)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    return digest


def _find_media_binary(name: str) -> str | None:
    if found := shutil.which(name):
        return found
    for prefix in ("/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"):
        c = os.path.join(prefix, name)
        if os.path.isfile(c) and os.access(c, os.X_OK):
            return c
    return None


def _generate_image_preview_jpeg(source_path: Path, max_bytes: int = 64_000) -> bytes | None:
    if sips := _find_media_binary("sips"):
        try:
            with tempfile.TemporaryDirectory(prefix="momo-img-thumb-") as tmp:
                out = Path(tmp) / "thumb.jpg"
                for side, q in ((640, 78), (480, 68), (320, 58)):
                    proc = subprocess.run([sips, "-s", "format", "jpeg", "-s", "formatOptions", str(q), "-Z", str(side), str(source_path), "--out", str(out)],
                                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3, check=False)
                    if proc.returncode != 0 or not out.is_file():
                        break
                    data = out.read_bytes()
                    if 0 < len(data) <= max_bytes:
                        return data
        except (OSError, subprocess.SubprocessError):
            pass
    try:
        from PIL import Image, ImageOps
        with Image.open(source_path) as img:
            img = ImageOps.exif_transpose(img)
            if img.mode not in ("RGB", "L"):
                img = img.convert("RGB")
            for side, q in ((640, 78), (480, 68), (320, 58)):
                r = img.copy()
                r.thumbnail((side, side))
                buf = io.BytesIO()
                r.save(buf, format="JPEG", quality=q, optimize=True)
                data = buf.getvalue()
                if 0 < len(data) <= max_bytes:
                    return data
    except Exception:
        return None
    return None


def parse_attachment_list(raw: str | None) -> list[dict[str, Any]]:
    if not raw:
        return []
    try:
        parsed = json.loads(raw)
    except (ValueError, TypeError):
        return []
    return [x for x in parsed if isinstance(x, dict)] if isinstance(parsed, list) else []


def format_attachment_placeholders(attachments_json: str | None) -> str:
    return " ".join(
        f"[{'图片' if item.get('kind') == 'image' else '附件'}{f': {name}' if (name := ' '.join(str(item.get('name') or '').split())) else ''}]"
        for item in parse_attachment_list(attachments_json)
    )


def sniff_attachment_media_type(source_path: Path) -> str:
    """Identify canonical media MIME type from magic bytes without trusting extensionless filenames."""
    try:
        with source_path.open("rb") as f:
            head = f.read(64)
    except OSError:
        return "application/octet-stream"
    if len(head) >= 12 and head[4:8] == b"ftyp":
        ftyp_size = struct.unpack(">I", head[:4])[0]
        compat_end = min(len(head), ftyp_size) if ftyp_size >= 16 else 16
        major = head[8:12]
        compat = {head[i : i + 4] for i in range(16, compat_end, 4) if i + 4 <= compat_end}
        brands = {major} | compat
        if major == b"qt  ":
            return "video/quicktime"
        if major in (b"M4V ", b"M4VH", b"M4VP"):
            return "video/x-m4v"
        if major in (b"heic", b"heix", b"hevc", b"hevx"):
            return "image/heic"
        if major in (b"mif1", b"msf1"):
            return "image/heif"
        if major in (b"avif", b"avis"):
            return "image/avif"
        if major == b"M4A ":
            return "audio/mp4"
        if brands & {b"mp41", b"mp42", b"isom", b"iso2", b"iso5", b"iso6", b"avc1", b"mp71", b"dash", b"3gp4", b"3gp5", b"f4v "}:
            return "video/mp4"
        if b"qt  " in brands:
            return "video/quicktime"
        if brands & {b"M4V ", b"M4VH", b"M4VP"}:
            return "video/x-m4v"
    if head.startswith(b"\x1a\x45\xdf\xa3") and b"webm" in head.lower():
        return "video/webm"
    if head.startswith(b"\x89PNG\r\n\x1a\n"):
        return "image/png"
    if head.startswith(b"\xff\xd8\xff"):
        return "image/jpeg"
    if head.startswith((b"GIF87a", b"GIF89a")):
        return "image/gif"
    if len(head) >= 12 and head[:4] == b"RIFF" and head[8:12] == b"WEBP":
        return "image/webp"
    if head.startswith(b"%PDF-"):
        return "application/pdf"
    if len(head) >= 12 and head[:4] == b"RIFF" and head[8:12] == b"WAVE":
        return "audio/wav"
    if head.startswith(b"ID3") or (
        len(head) >= 3
        and head[0] == 0xFF
        and head[1] in (0xFB, 0xFA, 0xF3, 0xF2)
        and (head[2] >> 4) not in (0x00, 0x0F)
        and ((head[2] >> 2) & 0x03) != 0x03
    ):
        return "audio/mpeg"
    return "application/octet-stream"


def _probe_iso_bmff_duration(source_path: Path) -> float | None:
    """Pure-Python MP4/MOV/M4V duration reader via ISO BMFF `moov -> mvhd` box (zero subprocesses)."""
    try:
        file_size = source_path.stat().st_size
        if file_size < 16:
            return None
        with source_path.open("rb") as f:
            def _walk(start: int, end: int, depth: int = 0) -> float | None:
                pos = start
                boxes = 0
                while pos + 8 <= end and boxes < 256:
                    boxes += 1
                    f.seek(pos)
                    hdr = f.read(8)
                    if len(hdr) < 8:
                        break
                    size, btype = struct.unpack(">I4s", hdr)
                    hdr_len = 8
                    if size == 1:
                        ext = f.read(8)
                        if len(ext) < 8:
                            break
                        size = struct.unpack(">Q", ext)[0]
                        hdr_len = 16
                    elif size == 0:
                        size = end - pos
                    if size < hdr_len or pos + size > end:
                        break
                    payload_start = pos + hdr_len
                    payload_end = pos + size
                    if btype == b"moov" and depth < 2:
                        if (found := _walk(payload_start, payload_end, depth + 1)) is not None:
                            return found
                    elif btype == b"mvhd" and payload_end - payload_start >= 20:
                        f.seek(payload_start)
                        data = f.read(min(32, payload_end - payload_start))
                        version = data[0]
                        if version == 0 and len(data) >= 20:
                            timescale, duration = struct.unpack(">II", data[12:20])
                            if duration == 0xFFFFFFFF:
                                duration = 0
                        elif version == 1 and len(data) >= 32:
                            timescale, duration = struct.unpack(">IQ", data[20:32])
                            if duration == 0xFFFFFFFFFFFFFFFF:
                                duration = 0
                        else:
                            timescale, duration = 0, 0
                        if timescale > 0 and duration > 0:
                            val = duration / timescale
                            if math.isfinite(val) and 0 < val <= 86_400:
                                return round(val, 1)
                    pos = payload_end
                return None

            return _walk(0, file_size)
    except OSError:
        return None


def _generate_video_preview_and_duration(
    source_path: Path,
    max_bytes: int = 64_000,
    *,
    ext_hint: str = "",
    need_preview: bool = True,
    need_duration: bool = True,
) -> tuple[bytes | None, float | None]:
    dur, preview = None, None
    if need_duration:
        if ffprobe := _find_media_binary("ffprobe"):
            try:
                proc = subprocess.run([ffprobe, "-v", "error", "-show_entries", "format=duration", "-of", "default=noprint_wrappers=1:nokey=1", str(source_path)],
                                      capture_output=True, text=True, timeout=3, check=False)
                if proc.returncode == 0:
                    val = float((proc.stdout or "").strip())
                    if math.isfinite(val) and 0 < val <= 86_400:
                        dur = round(val, 1)
            except (OSError, ValueError, subprocess.SubprocessError):
                pass
        if dur is None:
            dur = _probe_iso_bmff_duration(source_path)
    if not need_preview:
        return None, dur
    if ffmpeg := _find_media_binary("ffmpeg"):
        try:
            with tempfile.TemporaryDirectory(prefix="momo-vid-thumb-") as tmp:
                out = Path(tmp) / "poster.jpg"
                seeks = ("0.2", "0") if (dur is not None and dur >= 0.4) else ("0",)
                for seek in seeks:
                    for side, qs in ((640, "5"), (480, "8"), (320, "12")):
                        proc = subprocess.run([ffmpeg, "-y", "-v", "error", "-ss", seek, "-i", str(source_path), "-frames:v", "1",
                                               "-vf", f"scale='min({side},iw)':'min({side},ih)':force_original_aspect_ratio=decrease", "-q:v", qs, str(out)],
                                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3, check=False)
                        if proc.returncode != 0 or not out.is_file():
                            break
                        data = out.read_bytes()
                        if 0 < len(data) <= max_bytes:
                            preview = data
                            break
                    if preview is not None:
                        break
        except (OSError, subprocess.SubprocessError):
            pass
    if preview is None and sys.platform == "darwin" and (qlmanage := _find_media_binary("qlmanage")):
        try:
            with tempfile.TemporaryDirectory(prefix="momo-vid-ql-") as tmp:
                tmp_dir = Path(tmp)
                target = source_path
                if not target.suffix:
                    suffix = ext_hint if ext_hint.startswith(".") else (f".{ext_hint}" if ext_hint else ".mp4")
                    linked = tmp_dir / f"video{suffix}"
                    os.symlink(source_path.resolve(), linked)
                    target = linked
                proc = subprocess.run([qlmanage, "-t", "-s", "640", "-o", str(tmp_dir), str(target)],
                                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5, check=False)
                if proc.returncode == 0:
                    thumb_png = tmp_dir / f"{target.name}.png"
                    if thumb_png.is_file():
                        preview = _generate_image_preview_jpeg(thumb_png, max_bytes=max_bytes)
        except (OSError, subprocess.SubprocessError):
            pass
    return preview, dur


def is_immersive_story_html(name: str, media_type: str, text: str) -> bool:
    if "html" not in str(media_type or "").lower() and Path(str(name or "")).suffix.lower() not in {".html", ".htm"}:
        return False
    return bool(_STORY_PRESENTATION_META.search(text[:4096]))


def is_text_document_attachment(item: dict) -> bool:
    if item.get("kind") != "document":
        return False
    mime = str(item.get("media_type") or "").lower()
    return mime.startswith("text/") or mime == "application/json" or "html" in mime or "markdown" in mime or Path(str(item.get("name") or "")).suffix.lower() in {".html", ".htm", ".md", ".markdown"}


def externalize_attachments(attachments: list[dict], asset_directory: Path, *, include_binary: bool = True, preview_cache: dict[str, str | None] | None = None) -> tuple[list[dict], bool]:
    updated, changed = [], False
    for item in attachments:
        if not isinstance(item, dict) or item.get("asset_sha256") is not None or item.get("recording") is not None:
            updated.append(item)
            continue
        if item.get("data") is None and isinstance(item.get("text"), str) and item["text"] and is_text_document_attachment(item):
            raw = item["text"].encode("utf-8")
            rewritten = {**{k: v for k, v in item.items() if k != "text"}, "byte_count": len(raw), "asset_sha256": _store_deliverable_asset(asset_directory, raw)}
            if not rewritten.get("presentation") and is_immersive_story_html(str(item.get("name") or ""), str(item.get("media_type") or ""), item["text"]):
                rewritten["presentation"] = "story"
            updated.append(rewritten)
            changed = True
        elif include_binary and item.get("text") is None and isinstance(item.get("data"), str) and item["data"]:
            try:
                raw = base64.b64decode(item["data"], validate=True)
            except (ValueError, TypeError):
                updated.append(item)
                continue
            if not raw:
                updated.append(item)
                continue
            digest = _store_deliverable_asset(asset_directory, raw)
            rewritten = {**{k: v for k, v in item.items() if k != "data"}, "byte_count": len(raw), "asset_sha256": digest}
            if rewritten.get("kind") == "image" and not rewritten.get("preview"):
                if preview_cache is not None and digest in preview_cache:
                    prev = preview_cache[digest]
                else:
                    mime = str(rewritten.get("media_type") or "").lower()
                    if mime in {"image/png", "image/jpeg"} and len(raw) <= 64_000:
                        prev = item["data"]
                    else:
                        thumb = _generate_image_preview_jpeg(asset_directory / digest)
                        prev = base64.b64encode(thumb).decode("ascii") if thumb is not None else None
                    if preview_cache is not None:
                        preview_cache[digest] = prev
                if prev is not None:
                    rewritten["preview"] = prev
            elif (
                str(rewritten.get("media_type") or "").lower().startswith("video/")
                or Path(str(rewritten.get("name") or "")).suffix.lower() in {".mp4", ".mov", ".m4v", ".webm"}
            ) and (not rewritten.get("preview") or rewritten.get("duration_seconds") is None):
                ext_hint = Path(str(rewritten.get("name") or "")).suffix.lower() or ".mp4"
                poster, dur = _generate_video_preview_and_duration(
                    asset_directory / digest,
                    ext_hint=ext_hint,
                    need_preview=not rewritten.get("preview"),
                    need_duration=rewritten.get("duration_seconds") is None,
                )
                if not rewritten.get("preview") and poster is not None:
                    rewritten["preview"] = base64.b64encode(poster).decode("ascii")
                if rewritten.get("duration_seconds") is None and dur is not None:
                    rewritten["duration_seconds"] = dur
            updated.append(rewritten)
            changed = True
        else:
            updated.append(item)
    return updated, changed


def collect_deliverable_attachments(
    text: str | None, *, allowed_roots, extra_dirs=(), source_key: str = "", asset_directory: Path | None = None,
    max_items: int = 4, max_text_bytes: int = 512_000, max_inline_bytes: int = _INLINE_FILE_BYTES,
    max_image_bytes: int | None = None, max_binary_bytes: int | None = None,
    max_total_bytes: int = _MESSAGE_TOTAL_ATTACHMENT_BYTES, delivery_errors: list[str] | None = None,
    delivery_cwd: Path | None = None, legacy_since_ns: int | None = None, allow_legacy_scan: bool = True,
) -> list[dict] | None:
    resolved_roots, root_aliases, workspace_root = [], [], None
    for idx, root in enumerate(allowed_roots):
        try:
            raw_r, exp_r = Path(root), Path(root).expanduser()
            r = exp_r.resolve()
        except (OSError, RuntimeError, ValueError):
            continue
        if r.is_dir():
            if idx == 0:
                workspace_root = r
            if r not in resolved_roots:
                resolved_roots.append(r)
            for alias in (str(raw_r), str(exp_r), str(r)):
                if alias and not any(a == alias for a, _ in root_aliases):
                    root_aliases.append((alias.rstrip("/"), r))

    explicit_dirs: list[Path] = []
    for d in extra_dirs:
        try:
            local_dir = Path(d).expanduser().absolute()
            rd = local_dir.resolve()
        except (OSError, RuntimeError, ValueError):
            continue
        if not rd.is_dir() or rd in resolved_roots or rd in explicit_dirs:
            continue
        for alias, root in root_aliases:
            ap = Path(alias).absolute()
            if local_dir.is_relative_to(ap) and rd == root / local_dir.relative_to(ap):
                explicit_dirs.append(rd)
                break

    if delivery_cwd is not None:
        explicit_dirs = [workspace_root] if workspace_root and delivery_cwd.absolute() in {Path(a).absolute() for a, r in root_aliases if r == workspace_root} else []

    explicit_files: set[Path] = set()
    ordered_files: list[Path] = []
    seen_paths: set[Path] = set()

    def _is_allowed(cand: Path, *, delivery: bool = False, legacy_path: bool = False) -> Path | None:
        try:
            rp = cand.expanduser().resolve()
        except (OSError, RuntimeError, ValueError):
            return None
        if not rp.is_file() or rp != cand:
            return None
        matched = next((r for r in resolved_roots if rp.is_relative_to(r)), None)
        if matched is None:
            return None
        parts = rp.relative_to(matched).parts
        if any(p.startswith('.') or p.lower() in _IGNORED_DIRNAMES for p in parts[:-1]) or rp.name.startswith('.') or rp.name.lower() in _IGNORED_FILENAMES:
            return None
        if not any(rp.is_relative_to(d) for d in explicit_dirs):
            return None
        ext = rp.suffix.lower()
        allowed_exts = _DELIVERABLE_EXTENSIONS if delivery else ((_DELIVERABLE_EXTENSIONS - _EXPLICIT_ONLY) if legacy_path else _AUTO_SCAN_PRIORITY)
        return rp if ext in allowed_exts else None

    def _add(p: Path | None) -> None:
        if p is not None and p not in seen_paths:
            seen_paths.add(p)
            ordered_files.append(p)

    def _note(problem: str) -> None:
        if delivery_errors is not None and problem not in delivery_errors:
            if len(delivery_errors) < 8:
                delivery_errors.append(problem)
            elif len(delivery_errors) == 8:
                delivery_errors.append("还有其他附件未发送。")

    def _file_failure(path: Path, reason: str) -> None:
        name = ''.join(ch if ch.isalnum() or ch in ' .-_' else ' ' for ch in path.name[:80]).strip()
        _note(f"附件「{name or '未命名文件'}」未发送：{reason}")

    prefixes = [_WORKSPACE_VAR, *(a for a, _ in root_aliases)]
    abs_re = re.compile(_PATH_START + "(?:" + "|".join(map(re.escape, prefixes)) + r""")/[^\s`"'<>()\[\]{}，。；：！？）》】]+""")
    legacy_reference = False

    def _resolve_ref(raw: str, *, delivery: bool) -> None:
        nonlocal legacy_reference
        if not delivery:
            if not any(raw.startswith(p + '/') for p in prefixes):
                return
            legacy_reference = True
        path = Path(raw)
        if path.suffix.lower() not in _DELIVERABLE_EXTENSIONS or ":" in raw or ".." in path.parts or "\x00" in raw:
            if delivery:
                _note("有附件未发送：路径或文件格式不受支持。")
            return
        if raw.startswith(_WORKSPACE_VAR + '/'):
            cands = [workspace_root.joinpath(*path.parts[1:])] if workspace_root else []
        elif path.is_absolute():
            cands = [r / path.relative_to(a) for a, r in root_aliases if path.is_relative_to(a)]
        elif delivery and not raw.startswith(("$", "~")):
            cands = [d / path for d in explicit_dirs]
        else:
            cands = []
        matches = {p for c in cands if (p := _is_allowed(c, delivery=delivery, legacy_path=not delivery)) is not None}
        if len(matches) != 1:
            if delivery:
                reason = "当前任务目录中找不到唯一对应的文件。"
                (_file_failure(path, reason) if (not path.is_absolute() and not raw.startswith(("$", "~"))) else _note("有附件未发送：" + reason))
            return
        f = matches.pop()
        explicit_files.add(f)
        _add(f)

    prose_lines = [line for line, prose in _reply_lines(text or "") if prose]
    declared = any(_DELIVERY_START.match(line) for line in prose_lines)
    for line in prose_lines:
        if _DELIVERY_START.match(line):
            if m := _DELIVERY_LINE.fullmatch(line):
                _resolve_ref(next(v for v in m.groups() if v is not None), delivery=True)
            else:
                _note("有附件未发送：请在单独一行用「附件：」标明准确路径。")
            continue
        if declared or '[' in line or ']' in line:
            continue
        for q in _INLINE_CODE.finditer(line):
            _resolve_ref(q[1], delivery=False)
        for u in abs_re.finditer(_INLINE_CODE.sub(' ', line)):
            _resolve_ref(_strip_path_punctuation(u[0]), delivery=False)

    extra_candidates: list[tuple[int, float, Path]] = []
    for ed in (() if (not allow_legacy_scan or declared or legacy_reference or delivery_cwd is not None) else explicit_dirs):
        try:
            folders = [ed, *(c for c in ed.iterdir() if c.is_dir() and not c.name.startswith('.') and c.name.lower() not in _IGNORED_DIRNAMES)]
        except OSError:
            continue
        for folder in folders:
            try:
                children = list(folder.iterdir())
            except OSError:
                continue
            for child in children:
                rp = _is_allowed(child)
                if rp is None or rp in seen_paths:
                    continue
                try:
                    extra_candidates.append((_AUTO_SCAN_PRIORITY[rp.suffix.lower()], -rp.stat().st_mtime, rp))
                except OSError:
                    continue

    paths_by_name: dict[str, set[Path]] = {}
    for _, _, rp in extra_candidates:
        paths_by_name.setdefault(rp.name.casefold(), set()).add(rp)
    for _, _, rp in sorted(extra_candidates):
        _add(rp) if len(paths_by_name[rp.name.casefold()]) == 1 else _note("有同名附件未自动发送：请标明要发送的准确路径。")

    if not ordered_files:
        return None

    attachments, total_text_bytes, total_attachment_bytes, wire_bytes = [], 0, 0, 2
    wire_limit = min(_DELIVERABLE_WIRE_BYTES, _MESSAGE_PAGE_BYTES - 64 * 1024 - len(json.dumps(text)))
    eff_bin = max_binary_bytes if max_binary_bytes is not None else (_BINARY_FILE_BYTES if asset_directory is not None else max_inline_bytes)
    eff_img = max_image_bytes if max_image_bytes is not None else (_IMAGE_FILE_BYTES if asset_directory is not None else max_inline_bytes)

    def _append(item: dict) -> bool:
        nonlocal wire_bytes
        sz = len(json.dumps(item)) + 2
        if wire_bytes + sz > wire_limit:
            return False
        attachments.append(item)
        wire_bytes += sz
        return True

    for rp in ordered_files:
        if len(attachments) >= max_items:
            if rp in explicit_files:
                _file_failure(rp, f"每条消息最多发送 {max_items} 个附件。")
            continue
        try:
            st = rp.stat()
        except OSError:
            _file_failure(rp, "文件无法读取。")
            continue
        if not declared and legacy_since_ns is not None and st.st_mtime_ns < legacy_since_ns:
            continue
        if st.st_size <= 0:
            _file_failure(rp, "文件为空。")
            continue
        ext = rp.suffix.lower()
        is_text, image_type = ext in _DELIVERABLE_DOC_TYPES, _DELIVERABLE_IMAGE_TYPES.get(ext)
        limit = (max(max_text_bytes, eff_bin) if asset_directory is not None else max_text_bytes) if is_text else (eff_img if image_type else eff_bin)
        too_large = "文本附件超过大小上限。" if (is_text and asset_directory is None) else f"单文件超过 {limit / 1048576:g} MiB 上限。"
        if st.st_size > limit or (is_text and asset_directory is None and total_text_bytes + st.st_size > max_text_bytes * 2):
            _file_failure(rp, too_large)
            continue
        if asset_directory is not None and total_attachment_bytes + st.st_size > max_total_bytes:
            _file_failure(rp, f"本条消息的附件总量超过 {max_total_bytes / 1048576:g} MiB 上限，请拆开发送。")
            continue
        try:
            with rp.open('rb') as stream:
                raw_bytes = stream.read(limit + 1)
        except OSError:
            _file_failure(rp, "文件无法读取。")
            continue
        if not raw_bytes or len(raw_bytes) > limit:
            _file_failure(rp, too_large if raw_bytes else "文件为空。")
            continue
        if asset_directory is not None and total_attachment_bytes + len(raw_bytes) > max_total_bytes:
            _file_failure(rp, f"本条消息的附件总量超过 {max_total_bytes / 1048576:g} MiB 上限，请拆开发送。")
            continue

        att_id = str(uuid.uuid5(uuid.NAMESPACE_URL, f"momo-deliverable:{source_key}:{rp}:{st.st_mtime_ns}:{st.st_size}"))
        if is_text:
            try:
                decoded = raw_bytes.decode('utf-8')
            except UnicodeDecodeError:
                _file_failure(rp, "文本不是 UTF-8，请转码后重试。")
                continue
            if not decoded.strip():
                _file_failure(rp, "文件为空。")
                continue
            item = {"id": att_id, "name": rp.name, "kind": "document", "media_type": _DELIVERABLE_DOC_TYPES[ext], "byte_count": len(raw_bytes)}
            if is_immersive_story_html(rp.name, item["media_type"], decoded):
                item["presentation"] = "story"
            if asset_directory is not None:
                try:
                    item["asset_sha256"] = _store_deliverable_asset(asset_directory, raw_bytes)
                except OSError:
                    _file_failure(rp, "附件暂存失败。")
                    continue
            elif len(raw_bytes) <= max_text_bytes and total_text_bytes + len(raw_bytes) <= max_text_bytes * 2:
                item["text"] = decoded
            else:
                _file_failure(rp, too_large)
                continue
            if _append(item):
                if "text" in item:
                    total_text_bytes += len(raw_bytes)
                total_attachment_bytes += len(raw_bytes)
            else:
                _file_failure(rp, "本条消息的附件总量超限，请拆开发送。")
        else:
            media_type = image_type or _DELIVERABLE_BINARY_TYPES[ext]
            item = {"id": att_id, "name": rp.name, "kind": "image" if image_type else "document", "media_type": media_type, "byte_count": len(raw_bytes)}
            preview_b64 = None
            if image_type in {"image/png", "image/jpeg"} and len(raw_bytes) <= 64_000:
                preview_b64 = base64.b64encode(raw_bytes).decode("ascii")
            elif image_type:
                if (thumb := _generate_image_preview_jpeg(rp)) is not None:
                    preview_b64 = base64.b64encode(thumb).decode("ascii")
            elif media_type.startswith("video/"):
                poster, dur = _generate_video_preview_and_duration(rp)
                if poster is not None:
                    preview_b64 = base64.b64encode(poster).decode("ascii")
                if dur is not None:
                    item["duration_seconds"] = dur
            if preview_b64 is not None:
                item["preview"] = preview_b64
            if asset_directory is not None:
                try:
                    item["asset_sha256"] = _store_deliverable_asset(asset_directory, raw_bytes)
                except OSError:
                    _file_failure(rp, "附件暂存失败。")
                    continue
            elif len(raw_bytes) <= max_inline_bytes:
                item["data"] = preview_b64 if (preview_b64 is not None and image_type in {"image/png", "image/jpeg"} and len(raw_bytes) <= 64_000) else base64.b64encode(raw_bytes).decode("ascii")
            else:
                _file_failure(rp, "本条消息的附件总量超限，请拆开发送。")
                continue
            if _append(item):
                total_attachment_bytes += len(raw_bytes)
            else:
                _file_failure(rp, "本条消息的附件总量超限，请拆开发送。")
    return attachments or None


class ProductStore:
    MESSAGE_RETENTION_SECONDS = 86400
    _EXTERNALIZE_WATERMARK_KEY = "externalize_inline_attachments_v2"

    def __init__(self, path, connection, *, asset_directory=None):
        self.notification_available = False
        self.asset_directory = Path(asset_directory) if asset_directory is not None else None
        db_path = Path(path)
        self.db = sqlite3.connect(db_path)
        self.db.row_factory = sqlite3.Row
        self.db.execute('PRAGMA journal_mode=WAL')
        ident = _conv_db_identity(db_path)
        with _CONVERSATION_SCHEMA_LOCK:
            schema_ready = ident is not None and ident in _CONVERSATION_SCHEMA_READY_KEYS
        if not schema_ready:
            self.db.executescript('''
            CREATE TABLE IF NOT EXISTS identity(id TEXT PRIMARY KEY, root TEXT NOT NULL, created REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS messages(seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT UNIQUE NOT NULL,
                role TEXT NOT NULL, content TEXT NOT NULL, created_at REAL NOT NULL,
                operation_id TEXT, run_id TEXT, source_key TEXT UNIQUE);
            CREATE TABLE IF NOT EXISTS inputs(operation_id TEXT PRIMARY KEY, content TEXT NOT NULL,
                run_id TEXT UNIQUE NOT NULL, owner_scope TEXT NOT NULL, target_run_id TEXT, target_generation INTEGER, state TEXT NOT NULL DEFAULT 'pending');
            CREATE TABLE IF NOT EXISTS completions(event_key TEXT PRIMARY KEY, owner TEXT NOT NULL,
                event_json TEXT NOT NULL, source_message_id INTEGER NOT NULL, prompt TEXT NOT NULL, origin_admission_id TEXT,
                state TEXT NOT NULL DEFAULT 'pending', admission_id TEXT, reported_message_id TEXT, result_text TEXT NOT NULL DEFAULT '',
                last_error TEXT, created_at REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS notifications(message_id TEXT PRIMARY KEY, state TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, next_attempt REAL NOT NULL DEFAULT 0);
            CREATE TABLE IF NOT EXISTS legacy_sessions(root TEXT PRIMARY KEY);
            CREATE TABLE IF NOT EXISTS legacy_consumptions(source_message_id INTEGER PRIMARY KEY, admission_id TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS reads(device TEXT PRIMARY KEY, through_seq INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS works(id TEXT PRIMARY KEY, native_root TEXT UNIQUE NOT NULL, origin_run_id TEXT, title TEXT NOT NULL, created_at REAL NOT NULL, context_through_seq INTEGER NOT NULL, context_json TEXT NOT NULL, cancel_requested INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE IF NOT EXISTS work_children(id TEXT PRIMARY KEY, work_id TEXT NOT NULL, origin_run_id TEXT, kind TEXT NOT NULL, native_id TEXT NOT NULL, incarnation REAL NOT NULL, generation INTEGER NOT NULL, title TEXT NOT NULL, state TEXT NOT NULL, cancel_requested INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE IF NOT EXISTS work_cancels(operation_id TEXT PRIMARY KEY, target TEXT NOT NULL, generation INTEGER NOT NULL, state TEXT NOT NULL DEFAULT 'pending');
            CREATE TABLE IF NOT EXISTS computer_waits(run_id TEXT PRIMARY KEY, work_id TEXT NOT NULL, generation INTEGER NOT NULL, tool_call_id TEXT, lease_epoch INTEGER, state TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS messages_assistant_run_seq ON messages(run_id, seq) WHERE role='assistant';
            CREATE TABLE IF NOT EXISTS report_retries(operation_id TEXT PRIMARY KEY, event_key TEXT NOT NULL, attempt INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS completion_attempts(admission_id TEXT PRIMARY KEY, event_key TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS computer_calls(call_id TEXT PRIMARY KEY, run_id TEXT NOT NULL, work_id TEXT NOT NULL, generation INTEGER NOT NULL, state TEXT NOT NULL, wait_reason TEXT, blocking_work_id TEXT, lease_epoch INTEGER);
            ''')
            _ensure_columns(self.db, (
                ('messages', 'source_session', 'TEXT'), ('messages', 'attachments_json', 'TEXT'),
                ('messages', 'confirmation_json', 'TEXT'), ('messages', 'reply_to_json', 'TEXT'),
                ('messages', 'work_ref_json', 'TEXT'),
                ('messages', 'notification_kind', 'TEXT'),
                ('inputs', 'work_id', 'TEXT'), ('inputs', 'intent', "TEXT NOT NULL DEFAULT 'legacy'"),
                ('inputs', 'delivery_state', "TEXT NOT NULL DEFAULT 'pending'"),
                ('inputs', 'attachments_json', 'TEXT'), ('inputs', 'reply_to_json', 'TEXT'),
                ('works', 'active_context', "TEXT NOT NULL DEFAULT '[]'"),
                ('work_cancels', 'target_run_id', 'TEXT'), ('completions', 'report_attempt', 'INTEGER NOT NULL DEFAULT 0'),
            ))
            ensure_chat_feedback_schema(self.db, db_path=db_path)
            from space_store import ensure_space_schema
            ensure_space_schema(self.db, db_path=db_path)
        with self.db:
            if not self.db.execute('SELECT 1 FROM identity').fetchone():
                self.db.execute('INSERT INTO identity VALUES(?,?,?)',
                                ('conversation-' + connection['assistant_id'], 'momo-main-' + connection['assistant_id'], time.time()))
        self.identity = dict(self.db.execute('SELECT * FROM identity').fetchone())
        if self.identity['root'] != 'momo-main-' + connection['assistant_id']:
            self.db.close()
            raise ValueError('Conversation belongs to another assistant')
        self.events = ConversationEvents(self.db, self.identity['id'])
        self.db.execute("UPDATE computer_calls SET state='ended' WHERE state!='ended'")
        with self.db:
            self.db.execute('INSERT OR IGNORE INTO works(id,native_root,title,created_at,context_through_seq,context_json) VALUES(?,?,?,?,?,?)',
                            (self.identity['root'], self.identity['root'], '之前的对话', time.time(), 0, '[]'))
            self.db.execute('UPDATE inputs SET work_id=? WHERE work_id IS NULL', (self.identity['root'],))
        db_path.chmod(0o600)
        if (final_ident := _conv_db_identity(db_path)) is not None:
            with _CONVERSATION_SCHEMA_LOCK:
                if len(_CONVERSATION_SCHEMA_READY_KEYS) >= 256:
                    _CONVERSATION_SCHEMA_READY_KEYS.clear()
                _CONVERSATION_SCHEMA_READY_KEYS.add(final_ident)

    def _prepare_message_attachments(self, attachments):
        if not attachments or self.asset_directory is None:
            return attachments or None
        return externalize_attachments(attachments, self.asset_directory)[0]

    def externalize_inline_attachments(self, asset_directory=None, *, include_binary: bool = True) -> int:
        target_dir = Path(asset_directory) if asset_directory is not None else self.asset_directory
        if target_dir is None:
            return 0
        resolved_dir = str(target_dir.resolve())
        max_seq = int(self.db.execute("SELECT coalesce(max(seq), 0) FROM messages").fetchone()[0])
        max_cursor = int(self.db.execute("SELECT coalesce(max(cursor), 0) FROM conversation_events").fetchone()[0])
        after_seq = after_cursor = 0
        if include_binary:
            wm = _json_dict((self.db.execute("SELECT payload FROM conversation_event_state WHERE key=?", (self._EXTERNALIZE_WATERMARK_KEY,)).fetchone() or [None])[0])
            if wm.get("asset_dir") == resolved_dir:
                after_seq, after_cursor = int(wm.get("max_seq", 0)), int(wm.get("max_cursor", 0))
            if after_seq >= max_seq and after_cursor >= max_cursor:
                return 0

        msg_where = ("seq > ? AND attachments_json IS NOT NULL AND (instr(attachments_json, '\"text\"') > 0 OR instr(attachments_json, '\"data\"') > 0)"
                     if include_binary else "seq > ? AND attachments_json IS NOT NULL AND instr(attachments_json, '\"text\"') > 0")
        ev_where = ("cursor > ? AND kind IN ('message.created', 'run.event') AND (instr(payload, '\"text\"') > 0 OR instr(payload, '\"data\"') > 0 OR (kind = 'run.event' AND instr(payload, '\"attachments\"') > 0))"
                    if include_binary else "cursor > ? AND kind IN ('message.created', 'run.event') AND instr(payload, '\"text\"') > 0")

        msg_cands: list[tuple[str, list[dict]]] = []
        for row in self.db.execute(f"SELECT id, attachments_json FROM messages WHERE {msg_where}", (after_seq,)).fetchall():
            try:
                parsed = json.loads(row["attachments_json"])
            except ValueError:
                continue
            if isinstance(parsed, list):
                msg_cands.append((row["id"], parsed))

        known_ids: set[str] | None = None
        ev_cands: list[tuple[int, str, dict, bool]] = []
        for row in self.db.execute(f"SELECT cursor, kind, payload FROM conversation_events WHERE {ev_where}", (after_cursor,)).fetchall():
            payload = _json_dict(row["payload"])
            if not payload:
                continue
            kind, stripped = row["kind"], False
            if include_binary and kind == "run.event":
                re_obj = payload.get("run_event")
                if isinstance(re_obj, dict) and re_obj.get("event") == "message.committed" and isinstance(re_obj.get("message"), dict) and "attachments" in re_obj["message"]:
                    mid = re_obj["message"].get("id")
                    if isinstance(mid, str) and mid:
                        if known_ids is None:
                            known_ids = {r[0] for r in self.db.execute("SELECT id FROM messages").fetchall()}
                        if mid in known_ids:
                            del re_obj["message"]["attachments"]
                            stripped = True
            ev_cands.append((row["cursor"], kind, payload, stripped))

        def _att_containers(kind: str, payload: dict) -> list[dict]:
            if kind == "message.created":
                return [payload["message"]] if isinstance(payload.get("message"), dict) else []
            if kind == "run.event" and isinstance(payload.get("run_event"), dict):
                return [payload["run_event"][k] for k in ("message", "input") if isinstance(payload["run_event"].get(k), dict)]
            return []

        preview_cache: dict[str, str | None] = {}
        if include_binary:
            need_thumbs: set[str] = set()
            all_lists = [atts for _, atts in msg_cands] + [c["attachments"] for _, k, p, _ in ev_cands for c in _att_containers(k, p) if isinstance(c.get("attachments"), list)]
            for atts in all_lists:
                for it in atts:
                    if isinstance(it, dict) and it.get("kind") == "image" and not it.get("preview") and it.get("asset_sha256") is None and it.get("recording") is None and it.get("text") is None and isinstance(it.get("data"), str) and it["data"]:
                        try:
                            raw = base64.b64decode(it["data"], validate=True)
                        except (ValueError, TypeError):
                            continue
                        if not raw:
                            continue
                        dig = _store_deliverable_asset(target_dir, raw)
                        if str(it.get("media_type") or "").lower() in {"image/png", "image/jpeg"} and len(raw) <= 64_000:
                            preview_cache[dig] = it["data"]
                        elif dig not in preview_cache:
                            need_thumbs.add(dig)
            if len(need_thumbs) > 1:
                def _thumb(d: str) -> tuple[str, str | None]:
                    t = _generate_image_preview_jpeg(target_dir / d)
                    return d, (base64.b64encode(t).decode("ascii") if t is not None else None)
                with ThreadPoolExecutor(max_workers=min(6, len(need_thumbs))) as pool:
                    preview_cache.update(pool.map(_thumb, sorted(need_thumbs)))

        updates = []
        for mid, parsed in msg_cands:
            rewritten, chg = externalize_attachments(parsed, target_dir, include_binary=include_binary, preview_cache=preview_cache)
            if chg:
                updates.append((json.dumps(rewritten, ensure_ascii=False), mid))

        ev_updates = []
        for cursor, kind, payload, chg in ev_cands:
            for c in _att_containers(kind, payload):
                if isinstance(c.get("attachments"), list):
                    rewritten, c_chg = externalize_attachments(c["attachments"], target_dir, include_binary=include_binary, preview_cache=preview_cache)
                    if c_chg:
                        c["attachments"], chg = rewritten, True
            if chg:
                ev_updates.append((_compact_json(payload), cursor))

        if updates or ev_updates or include_binary:
            with self.db:
                if updates:
                    self.db.executemany("UPDATE messages SET attachments_json=? WHERE id=?", updates)
                if ev_updates:
                    self.db.executemany("UPDATE conversation_events SET payload=? WHERE cursor=?", ev_updates)
                if include_binary:
                    self.db.execute("INSERT OR REPLACE INTO conversation_event_state(key, payload) VALUES(?, ?)",
                                    (self._EXTERNALIZE_WATERMARK_KEY, _compact_json({"asset_dir": resolved_dir, "max_seq": max_seq, "max_cursor": max_cursor})))
        return len(updates)

    def externalize_inline_text_attachments(self, asset_directory=None) -> int:
        return self.externalize_inline_attachments(asset_directory=asset_directory, include_binary=False)

    @staticmethod
    def _canonical_reply_message_id(raw_id: str) -> str:
        t = raw_id.strip()
        if t.endswith(':user'):
            try:
                return 'user-' + str(uuid.UUID(t[:-5]))
            except ValueError:
                pass
        return t

    def resolve_reply_to(self, raw) -> tuple[dict | None, str | None, bool]:
        if raw is None:
            return None, None, False
        if not isinstance(raw, dict):
            raise ValueError('Invalid reply_to')
        if set(raw) - {'message_id', 'role', 'excerpt'}:
            raise ValueError('Invalid reply_to fields')
        raw_id = raw.get('message_id')
        if not isinstance(raw_id, str) or not raw_id.strip() or len(raw_id.encode('utf-8')) > 256 or any(c in raw_id for c in ('\n', '\r', '\0')):
            raise ValueError('Invalid reply_to message_id')
        raw_role = raw.get('role', 'assistant')
        if raw_role not in ('assistant', 'user'):
            raise ValueError('Invalid reply_to role')
        raw_ex = raw.get('excerpt', '')
        if not isinstance(raw_ex, str) or len(raw_ex.encode('utf-8')) > 2048:
            raise ValueError('Invalid reply_to excerpt')

        cid = self._canonical_reply_message_id(raw_id)
        row = self.db.execute('SELECT id, role, content, attachments_json FROM messages WHERE id=?', (cid,)).fetchone()
        if row is None and cid != raw_id.strip():
            row = self.db.execute('SELECT id, role, content, attachments_json FROM messages WHERE id=?', (raw_id.strip(),)).fetchone()
        if row is not None:
            if row['role'] not in ('assistant', 'user'):
                raise ValueError('Cannot reply to system message')
            body = _sanitize_reply_prompt_body(row['content'] or '', strip_choices=True, limit=1200)
            if not body and row['attachments_json']:
                body = ', '.join(name for a in parse_attachment_list(row['attachments_json']) if (name := str(a.get('name') or '').strip()))[:1200].strip()
            ex = _compact_reply_excerpt(body, strip_choices=False, limit=200)
            if not ex:
                raise ValueError('Referenced message has no replyable content')
            return {'message_id': str(row['id']), 'role': str(row['role']), 'excerpt': ex}, body, True
        ex = _compact_reply_excerpt(raw_ex, strip_choices=True, limit=200)
        if not ex:
            raise ValueError('Invalid reply_to excerpt')
        return {'message_id': cid, 'role': raw_role, 'excerpt': ex}, ex, False

    def accept(self, operation, content, scope, target=None, generation=None, work_id=None, active_context=None, attachments=None, reply_to=None):
        rt_json = _compact_json(reply_to) if reply_to else None

        def _existing():
            row = self.db.execute('SELECT * FROM inputs WHERE operation_id=?', (operation,)).fetchone()
            if not row:
                return None
            ex_rt = row['reply_to_json'] if 'reply_to_json' in row.keys() else None
            if (row['content'], row['target_run_id'], row['target_generation'], ex_rt) != (content, target, generation, rt_json) or (work_id and row['work_id'] != work_id):
                raise web.HTTPConflict(reason='operation_conflict')
            return dict(row)

        if (found := _existing()) is not None:
            return found
        msg_atts = self._prepare_message_attachments([{k: v for k, v in it.items() if k != 'data' or not it.get('preview')} for it in attachments]) if attachments else None
        msg_atts_json = json.dumps(msg_atts, ensure_ascii=False) if msg_atts else None
        with self.db:
            if (found := _existing()) is not None:
                return found
            run = 'run_momo_' + operation.replace('-', '')
            atts_json = json.dumps(attachments, ensure_ascii=False) if attachments else None
            if target is None:
                work_id = 'work-' + operation
                rows = self.db.execute("""SELECT m.seq,m.role,m.content,m.attachments_json FROM messages m LEFT JOIN inputs i ON i.operation_id=m.operation_id
                    WHERE m.role IN ('user','assistant') AND (i.intent IS NULL OR i.intent!='steer' OR i.delivery_state='applied') ORDER BY m.seq DESC LIMIT 40""").fetchall()
                hist, sz = [], 0
                for r in rows:
                    raw_body = str(r['content'] or '')
                    body = raw_body if raw_body.strip() else format_attachment_placeholders(r['attachments_json'])
                    if not body:
                        continue
                    sz += len(body.encode())
                    if sz > 24576:
                        break
                    hist.append({'role': r['role'], 'content': body})
                title = ' '.join(content.split())[:64] or (attachments[0]['name'][:64] if attachments else '任务')
                self.db.execute('INSERT INTO works(id,native_root,origin_run_id,title,created_at,context_through_seq,context_json) VALUES(?,?,?,?,?,?,?)',
                                (work_id, 'momo-work-' + operation, run, title, time.time(), rows[0]['seq'] if rows else 0, json.dumps(hist[::-1], ensure_ascii=False)))
                self.db.execute('UPDATE works SET active_context=? WHERE id=?', (json.dumps(active_context or [], ensure_ascii=False), work_id))
            self.db.execute('INSERT INTO inputs(operation_id,content,run_id,owner_scope,target_run_id,target_generation,work_id,intent,attachments_json,reply_to_json) VALUES(?,?,?,?,?,?,?,?,?,?)',
                            (operation, content, run, scope, target, generation, work_id, 'steer' if target else 'new', atts_json, rt_json))
            self.db.execute('INSERT INTO messages(id,role,content,created_at,operation_id,run_id,attachments_json,reply_to_json) VALUES(?,?,?,?,?,?,?,?)',
                            ('user-' + operation, 'user', content, time.time(), operation, run, msg_atts_json, rt_json))
            self.message_event('user-' + operation)
        return dict(self.db.execute('SELECT * FROM inputs WHERE operation_id=?', (operation,)).fetchone())

    @staticmethod
    def _format_message(row):
        item = dict(row)
        if item.get('notification_kind') is None:
            item.pop('notification_kind', None)
        for src, dst, dict_only in (
            ('attachments_json', 'attachments', False),
            ('confirmation_json', 'confirmation', False),
            ('reply_to_json', 'reply_to', True),
            ('work_ref_json', 'work_ref', True),
        ):
            if raw := item.pop(src, None):
                try:
                    parsed = json.loads(raw)
                    if not dict_only or isinstance(parsed, dict):
                        item[dst] = parsed
                except ValueError:
                    pass
        return item

    def message_states(self, operation_ids=None):
        q = "SELECT operation_id,delivery_state FROM inputs WHERE intent='steer'"
        if operation_ids is not None:
            if not operation_ids:
                return {}
            q += ' AND operation_id IN (' + ','.join('?' for _ in operation_ids) + ')'
        return {'user-' + r['operation_id']: r['delivery_state'] for r in self.db.execute(q, operation_ids or ())}

    @staticmethod
    def wire_json(value):
        return json.dumps(value, ensure_ascii=False, separators=(',', ':'), allow_nan=False)

    @classmethod
    def wire_size(cls, value):
        return len(cls.wire_json(value).encode('utf-8'))

    def page(self, after=0, before=None, limit=100):
        cmp_op, cursor, order = ('<', before, 'DESC') if before is not None else ('>', after, 'ASC')
        rows = self.db.execute(f"""SELECT m.*,i.delivery_state FROM messages m
            LEFT JOIN inputs i ON i.operation_id=m.operation_id AND i.intent='steer'
            WHERE m.seq {cmp_op} ? ORDER BY m.seq {order} LIMIT ?""", (cursor, limit + 1))
        data, size, more = [], self.wire_size(dict(data=[], next_cursor=cursor, has_more=False)), False
        try:
            for row in rows:
                if len(data) >= limit:
                    more = True
                    break
                item = self._format_message(row)
                if item['delivery_state'] is None:
                    del item['delivery_state']
                ws = self.wire_size(item) + bool(data) + len(str(item['seq'])) - len(str(cursor))
                if data and size + ws > _MESSAGE_PAGE_BYTES:
                    more = True
                    break
                data.append(item)
                size += ws
                cursor = item['seq']
        finally:
            rows.close()
        if before is not None:
            data.reverse()
        fb = self.feedback_for_messages([it['id'] for it in data])
        return dict(data=data, next_cursor=cursor, has_more=more, message_feedback=fb['message_feedback'], choice_states=fb['choice_states'])

    @staticmethod
    def _format_choice_state(row) -> dict:
        sel = _json_dict(row['selected_json'])
        return {
            'message_id': row['message_id'], 'card_key': row['card_key'], 'card_id': row['card_id'] or '',
            'card_kind': str(sel.get('card_kind') or 'choice'), 'card_topic': str(sel.get('card_topic') or ''),
            'card_title': str(sel.get('card_title') or ''), 'disposition': row['disposition'], 'status': row['status'],
            'selected_option_ids': list(sel.get('selected_option_ids') or []),
            'selected_labels': list(sel.get('selected_labels') or []),
            'unselected_labels': list(sel.get('unselected_labels') or []),
            'reason': row['reason'] or '', 'reply_message_id': row['reply_message_id'],
            'operation_id': row['operation_id'], 'updated_at': row['updated_at'],
        }

    def _freeze_feedback_context(self, msg_row) -> dict:
        prev_u = self.db.execute("SELECT content FROM messages WHERE role='user' AND seq < ? ORDER BY seq DESC LIMIT 1", (msg_row['seq'],)).fetchone()
        raw = str(msg_row['content'] or '')
        topic = next((str(s.get('topic') or s.get('card_topic') or '').strip()[:80] for s in _parse_momo_choices_blocks(raw) if str(s.get('topic') or s.get('card_topic') or '').strip()), '')
        return {
            'user_prompt_excerpt': _compact_excerpt(prev_u['content'] if prev_u else ''),
            'assistant_excerpt': _compact_excerpt(raw, strip_choices=True),
            'source_key': str(msg_row['source_key'] or '')[:160],
            'origin_kind': _classify_message_origin(msg_row['run_id'], msg_row['source_key']),
            'card_topic': topic, 'response_shape': _classify_response_shape(raw),
        }

    def _insert_feedback_event(self, op: str, event_type: str, mid: str, ckey: str, disp: str, payload: dict, msg_row, device: str, ts: float) -> None:
        self.db.execute(
            "INSERT INTO chat_feedback_events(operation_id,event_type,message_id,card_key,disposition,payload_json,context_json,device_id,created_at) VALUES(?,?,?,?,?,?,?,?,?)",
            (op, event_type, mid, ckey, disp, _compact_json(payload), _compact_json(self._freeze_feedback_context(msg_row)), device, ts),
        )

    @staticmethod
    def _validate_op_msg(operation_id: str, message_id: str, device_id: str) -> tuple[str, str, str]:
        op = str(operation_id or '').strip()
        if not op or len(op) > 128 or any(ord(c) < 32 for c in op):
            raise ValueError('Invalid operation_id')
        mid = str(message_id or '').strip()
        if not mid or len(mid) > 160:
            raise ValueError('Invalid message_id')
        return op, mid, (str(device_id or 'local').strip()[:128] or 'local')

    def feedback_for_messages(self, message_ids) -> dict:
        ids = list(dict.fromkeys(str(m) for m in (message_ids or ()) if m))
        if not ids:
            return {'message_feedback': {}, 'choice_states': {}}
        fb, ch = {}, {}
        for i in range(0, len(ids), 450):
            batch = ids[i:i + 450]
            ph = ','.join('?' for _ in batch)
            for r in self.db.execute(f"SELECT message_id, reaction FROM chat_message_reactions WHERE message_id IN ({ph})", batch):
                if r['reaction']:
                    fb[r['message_id']] = r['reaction']
            for r in self.db.execute(f"SELECT * FROM chat_choice_states WHERE message_id IN ({ph})", batch):
                ch[f"{r['message_id']}:{r['card_key']}"] = self._format_choice_state(r)
        return {'message_feedback': fb, 'choice_states': ch}

    def feedback_watermark(self) -> float:
        row = self.db.execute("SELECT MAX(ts) FROM (SELECT MAX(updated_at) AS ts FROM chat_message_reactions UNION ALL SELECT MAX(updated_at) AS ts FROM chat_choice_states UNION ALL SELECT MAX(created_at) AS ts FROM chat_feedback_events)").fetchone()
        return max(0.0, float(row[0])) if row and row[0] is not None else 0.0

    def feedback_since(self, after_ts: float | None = None, *, limit: int = _FEEDBACK_SINCE_DEFAULT_LIMIT) -> dict:
        lim = max(1, min(_FEEDBACK_SINCE_MAX_LIMIT, int(limit or _FEEDBACK_SINCE_DEFAULT_LIMIT)))
        is_init = after_ts is None or float(after_ts) <= 0.0
        since = 0.0 if is_init else float(after_ts)

        def _fetch(q_gt: str, q_eq: str, q_ex: str, col: str):
            rows = self.db.execute(q_gt, (since, lim + 1)).fetchall()
            if len(rows) <= lim:
                return rows, False, None
            page, b_ts = rows[:lim], float(rows[lim - 1][col])
            if float(rows[lim][col]) > b_ts:
                return page, True, b_ts
            earlier = [float(r[col]) for r in page if float(r[col]) < b_ts]
            if earlier:
                safe = earlier[-1]
                return [r for r in page if float(r[col]) <= safe], True, safe
            more = self.db.execute(q_ex, (b_ts,)).fetchone() is not None
            return self.db.execute(q_eq, (b_ts,)).fetchall(), more, (b_ts if more else None)

        rx, rx_t, rx_s = _fetch("SELECT message_id, reaction, updated_at FROM chat_message_reactions WHERE updated_at > ? ORDER BY updated_at ASC, message_id ASC LIMIT ?",
                                "SELECT message_id, reaction, updated_at FROM chat_message_reactions WHERE updated_at = ? ORDER BY message_id ASC",
                                "SELECT 1 FROM chat_message_reactions WHERE updated_at > ? LIMIT 1", "updated_at")
        clr, clr_t, clr_s = ([], False, None) if is_init else _fetch(
            "SELECT message_id, created_at FROM chat_feedback_events WHERE event_type='reaction_cleared' AND created_at > ? ORDER BY created_at ASC, message_id ASC LIMIT ?",
            "SELECT message_id, created_at FROM chat_feedback_events WHERE event_type='reaction_cleared' AND created_at = ? ORDER BY message_id ASC",
            "SELECT 1 FROM chat_feedback_events WHERE event_type='reaction_cleared' AND created_at > ? LIMIT 1", "created_at")
        ch, ch_t, ch_s = _fetch("SELECT * FROM chat_choice_states WHERE updated_at > ? ORDER BY updated_at ASC, message_id ASC, card_key ASC LIMIT ?",
                                "SELECT * FROM chat_choice_states WHERE updated_at = ? ORDER BY message_id ASC, card_key ASC",
                                "SELECT 1 FROM chat_choice_states WHERE updated_at > ? LIMIT 1", "updated_at")

        safe_bounds = [s for s in (rx_s, clr_s, ch_s) if s is not None]
        safe_ts = min(safe_bounds) if safe_bounds else None
        if safe_ts is not None:
            rx = [r for r in rx if float(r['updated_at']) <= safe_ts]
            clr = [r for r in clr if float(r['created_at']) <= safe_ts]
            ch = [r for r in ch if float(r['updated_at']) <= safe_ts]

        fb, choices, cleared_cands, max_ts = {}, {}, [], since
        for r in rx:
            if r['reaction']:
                fb[r['message_id']] = r['reaction']
            max_ts = max(max_ts, float(r['updated_at'] or 0))
        for r in clr:
            if r['message_id'] not in fb:
                cleared_cands.append(r['message_id'])
            max_ts = max(max_ts, float(r['created_at'] or 0))
        cleared: list[str] = []
        if cleared_cands:
            uniq = list(dict.fromkeys(cleared_cands))
            active: set[str] = set()
            for i in range(0, len(uniq), 450):
                b = uniq[i:i + 450]
                active.update(r['message_id'] for r in self.db.execute(f"SELECT message_id FROM chat_message_reactions WHERE message_id IN ({','.join('?' for _ in b)})", b))
            cleared = [m for m in uniq if m not in active]
        for r in ch:
            choices[f"{r['message_id']}:{r['card_key']}"] = self._format_choice_state(r)
            max_ts = max(max_ts, float(r['updated_at'] or 0))
        return {'message_feedback': fb, 'cleared_message_ids': cleared, 'choice_states': choices,
                'server_ts': safe_ts if safe_ts is not None else max_ts, 'has_more': bool(rx_t or clr_t or ch_t)}

    def record_message_feedback(self, operation_id: str, message_id: str, reaction: str | None, *, device_id: str = 'local', note: str = '', now: float | None = None) -> dict:
        op, mid, clean_dev = self._validate_op_msg(operation_id, message_id, device_id)
        if reaction is None or reaction == '':
            norm = None
        elif isinstance(reaction, str) and reaction.strip() in SUPPORTED_MESSAGE_REACTIONS:
            norm = reaction.strip()
        else:
            raise ValueError('Unsupported reaction')
        clean_note, ts = _redact_grant_tokens(str(note or '').strip())[:400], float(time.time() if now is None else now)
        ev_type, disp = ('reaction_set', norm) if norm else ('reaction_cleared', 'cleared')

        with self.db:
            if (ex := self.db.execute('SELECT * FROM chat_feedback_events WHERE operation_id=?', (op,)).fetchone()) is not None:
                if (ex['message_id'], ex['event_type'], ex['disposition']) != (mid, ev_type, disp):
                    raise ConversationConflictError('operation_conflict')
                cur = self.db.execute('SELECT reaction, updated_at FROM chat_message_reactions WHERE message_id=?', (mid,)).fetchone()
                return {'ok': True, 'idempotent': True, 'changed': False, 'message_id': mid,
                        'reaction': cur['reaction'] if cur else None, 'updated_at': cur['updated_at'] if cur else ex['created_at']}
            msg = self.db.execute('SELECT seq, id, role, content, run_id, source_key FROM messages WHERE id=?', (mid,)).fetchone()
            if msg is None:
                raise LookupError('Message not found')
            if msg['role'] != 'assistant':
                raise ValueError('Feedback is only supported on assistant messages')
            cur = self.db.execute('SELECT reaction, updated_at FROM chat_message_reactions WHERE message_id=?', (mid,)).fetchone()
            if norm is not None:
                if cur is not None and cur['reaction'] == norm:
                    return {'ok': True, 'idempotent': False, 'changed': False, 'message_id': mid, 'reaction': norm, 'updated_at': cur['updated_at']}
                payload = {'reaction': norm, **({'note': clean_note} if clean_note else {})}
                self._insert_feedback_event(op, ev_type, mid, '', disp, payload, msg, clean_dev, ts)
                self.db.execute("INSERT INTO chat_message_reactions(message_id,reaction,operation_id,updated_at) VALUES(?,?,?,?) ON CONFLICT(message_id) DO UPDATE SET reaction=excluded.reaction,operation_id=excluded.operation_id,updated_at=excluded.updated_at",
                                (mid, norm, op, ts))
                return {'ok': True, 'idempotent': False, 'changed': True, 'message_id': mid, 'reaction': norm, 'updated_at': ts}
            if cur is None:
                return {'ok': True, 'idempotent': False, 'changed': False, 'message_id': mid, 'reaction': None, 'updated_at': ts}
            self._insert_feedback_event(op, ev_type, mid, '', disp, {'reaction': None}, msg, clean_dev, ts)
            self.db.execute('DELETE FROM chat_message_reactions WHERE message_id=?', (mid,))
            return {'ok': True, 'idempotent': False, 'changed': True, 'message_id': mid, 'reaction': None, 'updated_at': ts}

    @staticmethod
    def _extract_recovery_reply(cur, *, fallback_reply_text: str = '', fallback_send_reply: bool = False) -> dict | None:
        if cur is None or cur['status'] != 'submitted':
            return None
        keys = set(cur.keys())
        op, txt, send = (cur['reply_op'] if 'reply_op' in keys else None) or '', (cur['reply_text'] if 'reply_text' in keys else None) or '', bool(cur['send_reply']) if 'send_reply' in keys else False
        if send and op and txt.strip():
            return {'reply_op': op, 'reply_text': txt}
        if not op and fallback_send_reply and fallback_reply_text.strip() and str(cur['reply_message_id'] or '').startswith('user-'):
            cand = str(cur['reply_message_id'])[5:]
            try:
                uuid.UUID(cand)
                return {'reply_op': cand, 'reply_text': fallback_reply_text}
            except ValueError:
                pass
        return None

    def record_choice_decision(
        self, operation_id: str, message_id: str, card_key: str, *, disposition: str | None = None,
        card_id: str | None = None, card_kind: str = 'choice', card_topic: str = '', card_title: str = '',
        selected_option_ids=(), selected_labels=(), unselected_labels=(), reason: str = '',
        reply_message_id: str | None = None, reply_op: str | None = None, reply_text: str = '',
        send_reply: bool = False, update_reason: bool = False, device_id: str = 'local', now: float | None = None,
    ) -> dict:
        op, mid, clean_dev = self._validate_op_msg(operation_id, message_id, device_id)
        ckey = str(card_key or '').strip()
        if not ckey or len(ckey) > 128 or any(ord(c) < 32 for c in ckey):
            raise ValueError('Invalid card_key')
        client_kind = str(card_kind or 'choice').strip().lower()
        if client_kind not in ('decision', 'choice', 'action_confirm'):
            raise ValueError('Invalid card_kind')
        clean_topic, raw_title = str(card_topic or '').strip()[:80], str(card_title or '').strip()
        clean_title, clean_cid = _redact_grant_tokens(raw_title)[:240], (str(card_id).strip()[:128] if card_id else None)
        clean_reason = _redact_grant_tokens(str(reason or '').strip())[:500]
        opt_ids = [str(x).strip()[:128] for x in (selected_option_ids or ()) if str(x).strip()][:12]
        raw_sel = [str(x).strip() for x in (selected_labels or ()) if str(x).strip()][:12]
        raw_unsel = [str(x).strip() for x in (unselected_labels or ()) if str(x).strip()][:12]
        sel_labels, unsel_labels = [_redact_grant_tokens(x)[:160] for x in raw_sel], [_redact_grant_tokens(x)[:160] for x in raw_unsel]
        raw_reply, ts = str(reply_text or ''), float(time.time() if now is None else now)
        norm_disp = str(disposition or '').strip().lower()
        if not update_reason:
            if norm_disp not in ('proceed', 'decline', 'defer'):
                raise ValueError('Invalid disposition')
        elif norm_disp == 'proceed':
            raise ValueError('Cannot change declined choice back to proceed')
        elif norm_disp and norm_disp not in ('decline', 'defer'):
            raise ValueError('Invalid disposition')
        exp_type = 'choice_reason_updated' if update_reason else 'choice_decided'

        with self.db:
            if (ex := self.db.execute('SELECT * FROM chat_feedback_events WHERE operation_id=?', (op,)).fetchone()) is not None:
                if (ex['message_id'], ex['card_key'], ex['event_type']) != (mid, ckey, exp_type) or (not update_reason and ex['disposition'] != norm_disp) or (update_reason and norm_disp and ex['disposition'] != norm_disp):
                    raise ConversationConflictError('operation_conflict')
                cur = self.db.execute('SELECT * FROM chat_choice_states WHERE message_id=? AND card_key=?', (mid, ckey)).fetchone()
                if cur is None:
                    raise ConversationConflictError('operation_conflict')
                rec = self._extract_recovery_reply(cur, fallback_reply_text=raw_reply, fallback_send_reply=send_reply)
                return {'ok': True, 'idempotent': True, 'changed': False, 'already_decided': False, 'choice_state': self._format_choice_state(cur), **({'_recovery_reply': rec} if rec else {})}

            msg = self.db.execute('SELECT seq, id, role, content, run_id, source_key FROM messages WHERE id=?', (mid,)).fetchone()
            if msg is None:
                raise LookupError('Message not found')
            if msg['role'] != 'assistant':
                raise ValueError('Choice decisions are only supported on assistant messages')
            clean_kind = _resolve_server_card_kind(msg['content'], card_key=ckey, card_id=clean_cid, client_kind=client_kind,
                                                   reply_text=raw_reply, selected_labels=raw_sel, unselected_labels=raw_unsel, card_title=raw_title)
            cur = self.db.execute('SELECT * FROM chat_choice_states WHERE message_id=? AND card_key=?', (mid, ckey)).fetchone()

            if update_reason:
                if cur is None:
                    raise ValueError('Choice card has not been decided yet')
                if cur['status'] != 'declined':
                    raise ConversationConflictError('choice_already_submitted')
                ex_sel = _json_dict(cur['selected_json'])
                p_kind = 'action_confirm' if clean_kind == 'action_confirm' else str(ex_sel.get('card_kind') or clean_kind)
                ev_payload = {'card_id': cur['card_id'], 'card_kind': p_kind, 'card_topic': str(ex_sel.get('card_topic') or clean_topic),
                              'card_title': str(ex_sel.get('card_title') or clean_title), 'selected_option_ids': list(ex_sel.get('selected_option_ids') or []),
                              'selected_labels': list(ex_sel.get('selected_labels') or []), 'unselected_labels': list(ex_sel.get('unselected_labels') or []), 'reason': clean_reason}
                self._insert_feedback_event(op, 'choice_reason_updated', mid, ckey, cur['disposition'], ev_payload, msg, clean_dev, ts)
                self.db.execute('UPDATE chat_choice_states SET reason=?, updated_at=? WHERE message_id=? AND card_key=?', (clean_reason, ts, mid, ckey))
                row = self.db.execute('SELECT * FROM chat_choice_states WHERE message_id=? AND card_key=?', (mid, ckey)).fetchone()
                return {'ok': True, 'idempotent': False, 'changed': True, 'already_decided': False, 'choice_state': self._format_choice_state(row)}

            if cur is not None:
                rec = self._extract_recovery_reply(cur, fallback_reply_text=raw_reply, fallback_send_reply=send_reply)
                return {'ok': True, 'idempotent': False, 'changed': False, 'already_decided': True, 'choice_state': self._format_choice_state(cur), **({'_recovery_reply': rec} if rec else {})}

            persist_send = bool(norm_disp == 'proceed' and send_reply and reply_op and raw_reply.strip())
            p_op, p_txt = (reply_op, raw_reply) if persist_send else (None, '')
            sel_obj = {'card_kind': clean_kind, 'card_topic': clean_topic, 'card_title': clean_title,
                       'selected_option_ids': opt_ids, 'selected_labels': sel_labels, 'unselected_labels': unsel_labels}
            ev_payload = {**sel_obj, 'card_id': clean_cid, 'reason': clean_reason, 'reply_message_id': reply_message_id if norm_disp == 'proceed' else None,
                          'reply_op': p_op, 'reply_text': _redact_grant_tokens(p_txt)[:1000] if persist_send else '', 'send_reply': persist_send}
            self._insert_feedback_event(op, 'choice_decided', mid, ckey, norm_disp, ev_payload, msg, clean_dev, ts)
            self.db.execute(
                "INSERT INTO chat_choice_states(message_id,card_key,card_id,disposition,status,selected_json,reason,reply_message_id,reply_op,reply_text,send_reply,operation_id,updated_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)",
                (mid, ckey, clean_cid, norm_disp, 'submitted' if norm_disp == 'proceed' else 'declined', _compact_json(sel_obj),
                 clean_reason, reply_message_id if norm_disp == 'proceed' else None, p_op, p_txt, 1 if persist_send else 0, op, ts),
            )
            row = self.db.execute('SELECT * FROM chat_choice_states WHERE message_id=? AND card_key=?', (mid, ckey)).fetchone()
            return {'ok': True, 'idempotent': False, 'changed': True, 'already_decided': False, 'choice_state': self._format_choice_state(row),
                    **({'_recovery_reply': {'reply_op': p_op, 'reply_text': p_txt}} if persist_send else {})}

    def _sync_message_event_payload(self, identifier):
        msg = self.db.execute('SELECT * FROM messages WHERE id=?', (identifier,)).fetchone()
        if msg is None:
            return None
        formatted = self._format_message(msg)
        row = self.db.execute(
            "SELECT cursor, payload FROM conversation_events WHERE kind='message.created' AND json_extract(payload,'$.message.id')=? ORDER BY cursor DESC LIMIT 1",
            (identifier,),
        ).fetchone()
        if row is not None:
            try:
                payload = json.loads(row['payload'])
            except ValueError:
                payload = None
            if isinstance(payload, dict) and isinstance(payload.get('message'), dict):
                payload['message'] = formatted
                self.db.execute('UPDATE conversation_events SET payload=? WHERE cursor=?', (_compact_json(payload), row['cursor']))
        return msg

    def promote_message_notification_kind(self, identifier, notification_kind, *, expected_from=None):
        norm_kind = str(notification_kind).strip() or None if notification_kind else None
        if not identifier or not norm_kind:
            return None
        with self.db:
            if expected_from is not None:
                cur = self.db.execute(
                    'UPDATE messages SET notification_kind=? WHERE id=? AND notification_kind=?',
                    (norm_kind, identifier, expected_from),
                )
            else:
                cur = self.db.execute('UPDATE messages SET notification_kind=? WHERE id=?', (norm_kind, identifier))
            if cur.rowcount > 0:
                return self._sync_message_event_payload(identifier)
            return self.db.execute('SELECT * FROM messages WHERE id=?', (identifier,)).fetchone()

    def append_assistant(self, key, content, created, run_id=None, attachments=None, confirmation=None, work_ref=None, notification_kind=None):
        prepared = self._prepare_message_attachments(attachments)
        atts_json = json.dumps(prepared, ensure_ascii=False) if prepared else None
        work_ref_json = _compact_json(work_ref) if isinstance(work_ref, dict) and work_ref else None
        norm_kind = str(notification_kind).strip() or None if notification_kind else None
        with self.db:
            if (found := self.db.execute('SELECT id, attachments_json, work_ref_json, notification_kind FROM messages WHERE source_key=?', (key,)).fetchone()):
                updated = False
                if atts_json and not found['attachments_json']:
                    self.db.execute('UPDATE messages SET attachments_json=? WHERE id=?', (atts_json, found['id']))
                    updated = True
                if work_ref_json and not found['work_ref_json']:
                    self.db.execute('UPDATE messages SET work_ref_json=? WHERE id=?', (work_ref_json, found['id']))
                    updated = True
                if norm_kind and not found['notification_kind']:
                    self.db.execute('UPDATE messages SET notification_kind=? WHERE id=?', (norm_kind, found['id']))
                    updated = True
                if updated:
                    self._sync_message_event_payload(found['id'])
                    if atts_json and atts_json != '[]' and not found['attachments_json']:
                        self.events.publish_ephemeral('resource.changed', {'resource': 'space'})
                return found['id']
            ident = 'assistant-' + hashlib.sha256(key.encode()).hexdigest()[:32]
            self.db.execute(
                'INSERT INTO messages(id,role,content,created_at,run_id,source_key,attachments_json,confirmation_json,work_ref_json,notification_kind) VALUES(?,?,?,?,?,?,?,?,?,?)',
                (ident, 'assistant', content, created, run_id, key, atts_json, json.dumps(confirmation, ensure_ascii=False) if confirmation else None, work_ref_json, norm_kind),
            )
            self.message_event(ident)
        return ident

    def append_legacy(self, key, role, content, created, run_id, session):
        if self.db.execute('SELECT 1 FROM messages WHERE source_key=?', (key,)).fetchone():
            return
        ident = 'legacy-' + hashlib.sha256(key.encode()).hexdigest()[:32]
        with self.db:
            self.db.execute('INSERT OR IGNORE INTO messages(id,role,content,created_at,run_id,source_key,source_session) VALUES(?,?,?,?,?,?,?)',
                            (ident, role, content, created, run_id, key, session))
            self.message_event(ident)

    def project_assistant(self, admission, ordinal, content, created, run_id, attachments=None):
        key = f'native-turn:{admission}:{ordinal}'
        prepared = self._prepare_message_attachments(attachments)
        atts_json = json.dumps(prepared, ensure_ascii=False) if prepared else None
        with self.db:
            if (found := self.db.execute('SELECT id, attachments_json FROM messages WHERE source_key=?', (key,)).fetchone()):
                if atts_json and not found['attachments_json']:
                    self.db.execute('UPDATE messages SET attachments_json=? WHERE id=?', (atts_json, found['id']))
                    if atts_json != '[]':
                        self.events.publish_ephemeral('resource.changed', {'resource': 'space'})
                return found['id']
            prev = self.db.execute('SELECT id,content,attachments_json FROM messages WHERE source_key=?', (f'turn:{admission}:{ordinal}',)).fetchone()
            if prev is None or prev['content'] != content:
                prev = self.db.execute("SELECT id,content,attachments_json FROM messages WHERE source_key LIKE ? AND run_id=? AND content=? ORDER BY seq LIMIT 1",
                                       (f'interim:{admission}:%', run_id, content)).fetchone()
            if prev is not None and prev['content'] == content:
                if atts_json and not prev['attachments_json']:
                    self.db.execute('UPDATE messages SET source_key=?, attachments_json=? WHERE id=?', (key, atts_json, prev['id']))
                    if atts_json != '[]':
                        self.events.publish_ephemeral('resource.changed', {'resource': 'space'})
                else:
                    self.db.execute('UPDATE messages SET source_key=? WHERE id=?', (key, prev['id']))
                return prev['id']
        return self.append_assistant(key, content, created, run_id, attachments=attachments)

    def message_event(self, identifier):
        msg = self.db.execute('SELECT * FROM messages WHERE id=?', (identifier,)).fetchone()
        self.events.append('message.created', {'message': self._format_message(msg)})
        if msg and msg['attachments_json'] and msg['attachments_json'] != '[]':
            self.events.publish_ephemeral('resource.changed', {'resource': 'space'})

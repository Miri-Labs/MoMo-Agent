"""Space gallery auto-ingestion, star curation, manual notes, and Profile preferences Markdown I/O."""
from __future__ import annotations

from collections import OrderedDict
from contextlib import contextmanager
import base64
import errno
import fcntl
import hashlib
import html
import io
import json
import math
import os
import re
import sqlite3
import stat
import subprocess
import tempfile
import threading
import time
import uuid
from pathlib import Path
from typing import Any

from momo_choices_parser import strip_momo_choices_blocks

_SPACE_SCHEMA_LOCK = threading.Lock()
_SPACE_SCHEMA_READY_KEYS: set[tuple[str, int, int]] = set()
_PROFILE_PREFS_LOCK = threading.Lock()
_ASSET_META_LOCK = threading.Lock()
_ASSET_META_CACHE: OrderedDict[tuple[str, str, str], Any] = OrderedDict()
_ASSET_META_CACHE_MAX = 512

MAX_PREFERENCES_BYTES = 256 * 1024
MAX_SPACE_NOTE_BYTES = 256 * 1024
MAX_SPACE_TITLE_CHARS = 200
MAX_SPACE_LIMIT = 500
DEFAULT_SPACE_LIMIT = 60
SPACE_THUMB_MAX_EDGE = 480
SPACE_THUMB_JPEG_QUALITY = 78

_SPACE_SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS space_stars(
    item_id TEXT PRIMARY KEY,
    starred_at REAL NOT NULL
);
CREATE INDEX IF NOT EXISTS space_stars_time ON space_stars(starred_at DESC);

CREATE TABLE IF NOT EXISTS space_notes(
    id TEXT PRIMARY KEY,
    kind TEXT NOT NULL,
    source TEXT NOT NULL,
    title TEXT NOT NULL,
    content TEXT NOT NULL,
    message_id TEXT,
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL
);
CREATE INDEX IF NOT EXISTS space_notes_updated ON space_notes(updated_at DESC);
CREATE INDEX IF NOT EXISTS space_notes_message ON space_notes(message_id) WHERE message_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS space_meta(
    key TEXT PRIMARY KEY,
    val INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS messages_with_attachments ON messages(seq DESC)
    WHERE attachments_json IS NOT NULL AND attachments_json != '' AND attachments_json != '[]';
"""

DEFAULT_PROFILE_PREFERENCES_MARKDOWN = """# 性格与相处偏好

> 这份 Markdown 由你和 MoMo 共同维护，你可以直接编辑，也可以在对话里随时口头调整。

## 沟通风格
- 先给结论和下一步，再按需补充背景，不堆砌套话。
- 涉及产品设计、交互或对比时，优先给出直观可交互的预览或清晰结构。
- 日常聊天轻松自然，聊正事时干脆利落。

## 主动与打扰分寸
- 无实质新进展或已覆盖事项保持静默，不发占位消息。
- 缺失记录不代表未在线下处理，多做准备、不反复催问。
- 重要外部发送、修改日历或删除操作前先确认。
"""

_KNOWN_EXTENSIONS = frozenset({
    ".html", ".htm", ".md", ".markdown", ".pdf", ".txt", ".csv", ".tsv", ".json",
    ".docx", ".xlsx", ".pptx", ".zip", ".mp4", ".mov", ".m4v", ".webm",
    ".mp3", ".m4a", ".wav", ".png", ".jpg", ".jpeg", ".webp", ".heic", ".heif", ".gif",
})
_VIDEO_EXTENSIONS = frozenset({".mp4", ".mov", ".m4v", ".webm"})
_HTML_EXTENSIONS = frozenset({".html", ".htm"})
_MARKDOWN_EXTENSIONS = frozenset({".md", ".markdown"})
_PLAIN_TEXT_DOC_EXTENSIONS = frozenset({".md", ".markdown", ".txt", ".csv", ".tsv", ".json"})
_BINARY_DOC_EXTENSIONS = frozenset({
    ".pdf", ".doc", ".docx", ".xls", ".xlsx", ".ppt", ".pptx", ".zip",
    ".gz", ".tar", ".tgz", ".7z", ".rar", ".dmg", ".bin", ".exe",
    ".pages", ".numbers", ".key",
})
_HTML_TITLE_RE = re.compile(r"<title\b[^>]*>(.*?)</title>", re.IGNORECASE | re.DOTALL)
_HTML_DESC_RE = re.compile(
    r"""<meta\b[^>]*name\s*=\s*["']?description["']?[^>]*content\s*=\s*["']([^"']+)["']"""
    r"""|<meta\b[^>]*content\s*=\s*["']([^"']+)["'][^>]*name\s*=\s*["']?description["']?""",
    re.IGNORECASE,
)
_HTML_HEADING_RE = re.compile(r"<h[12]\b[^>]*>(.*?)</h[12]>", re.IGNORECASE | re.DOTALL)
_HTML_TAG_RE = re.compile(r"<[^>]+>")
_MD_LINK_RE = re.compile(r"\[([^\[\]\n]+)\]\([^)\s]+\)")
_SPACE_ITEM_ID_RE = re.compile(r"^(?:att|msg|note):[^\x00-\x1f\r\n]{1,250}$")
_SHA256_RE = re.compile(r"^[a-f0-9]{64}$")
_SPACE_CURSOR_RE = re.compile(r"^[A-Za-z0-9_-]{1,360}$")


def _clean_origin_op_id(raw: str | None) -> str | None:
    if not isinstance(raw, str):
        return None
    cleaned = raw.strip()
    if not cleaned or len(cleaned) > 128 or any(ord(c) < 0x20 or ord(c) > 0x7E for c in cleaned):
        return None
    return cleaned


def _bump_space_rev(db: sqlite3.Connection) -> None:
    db.execute(
        "INSERT INTO space_meta(key, val) VALUES('rev', 1) "
        "ON CONFLICT(key) DO UPDATE SET val = val + 1"
    )


def encode_space_cursor(created_at: float, item_id: str) -> str:
    payload = json.dumps([round(float(created_at), 6), str(item_id)], separators=(",", ":")).encode("utf-8")
    return base64.urlsafe_b64encode(payload).decode("ascii").rstrip("=")


def decode_space_cursor(cursor: str | None) -> tuple[float, str] | None:
    if cursor is None or cursor == "":
        return None
    if not isinstance(cursor, str) or not _SPACE_CURSOR_RE.fullmatch(cursor):
        raise ValueError("Invalid space cursor")
    padded = cursor + ("=" * ((4 - len(cursor) % 4) % 4))
    try:
        raw = base64.urlsafe_b64decode(padded.encode("ascii"))
        parsed = json.loads(raw.decode("utf-8"))
    except (ValueError, TypeError, UnicodeDecodeError) as exc:
        raise ValueError("Invalid space cursor") from exc
    if not isinstance(parsed, list) or len(parsed) != 2:
        raise ValueError("Invalid space cursor")
    ts_raw, item_id = parsed
    if isinstance(ts_raw, bool) or not isinstance(ts_raw, (int, float)) or not math.isfinite(float(ts_raw)):
        raise ValueError("Invalid space cursor")
    if not isinstance(item_id, str) or not _SPACE_ITEM_ID_RE.fullmatch(item_id):
        raise ValueError("Invalid space cursor")
    return round(float(ts_raw), 6), item_id


def compute_space_etag(
    db: sqlite3.Connection,
    *,
    limit: int = DEFAULT_SPACE_LIMIT,
    cursor: str | None = None,
    db_path: str | Path | None = None,
) -> str:
    """O(1) indexed version tag for GET /momo/v1/space conditional 304 checks."""
    ensure_space_schema(db, db_path=db_path)
    msg_row = db.execute(
        "SELECT COUNT(*), COALESCE(MAX(seq), 0) FROM messages "
        "WHERE attachments_json IS NOT NULL AND attachments_json != '' AND attachments_json != '[]'"
    ).fetchone()
    star_row = db.execute("SELECT COUNT(*), COALESCE(MAX(starred_at), 0.0) FROM space_stars").fetchone()
    note_row = db.execute("SELECT COUNT(*), COALESCE(MAX(updated_at), 0.0) FROM space_notes").fetchone()
    rev_row = db.execute("SELECT val FROM space_meta WHERE key='rev'").fetchone()
    rev = int(rev_row[0]) if rev_row else 0
    sig = (
        f"sp2:{rev}:{int(msg_row[0])}:{int(msg_row[1])}"
        f":{int(star_row[0])}:{float(star_row[1]):.6f}"
        f":{int(note_row[0])}:{float(note_row[1]):.6f}"
        f":{int(limit)}:{cursor or ''}"
    )
    digest = hashlib.sha256(sig.encode("utf-8")).hexdigest()[:20]
    return f'W/"sp2-{digest}"'


def _normalize_etag_token(raw: str) -> str:
    s = raw.strip()
    if s.startswith("W/") or s.startswith("w/"):
        s = s[2:].strip()
    if len(s) >= 2 and s[0] == '"' and s[-1] == '"':
        s = s[1:-1]
    return s


def etags_match(if_none_match: str | None, current_etag: str) -> bool:
    if not if_none_match or not current_etag:
        return False
    target = _normalize_etag_token(current_etag)
    for part in if_none_match.split(","):
        token = part.strip()
        if not token:
            continue
        if token == "*" or _normalize_etag_token(token) == target:
            return True
    return False


def _db_identity(db: sqlite3.Connection, db_path: str | Path | None = None) -> tuple[str, int, int] | None:
    path_obj: Path | None = Path(db_path) if db_path is not None else None
    if path_obj is None:
        try:
            for row in db.execute("PRAGMA database_list").fetchall():
                if str(row[1]) == "main":
                    fp = str(row[2] or "").strip()
                    path_obj = Path(fp) if fp else None
                    break
        except sqlite3.Error:
            return None
    if path_obj is None:
        return None
    try:
        st = os.stat(path_obj)
        return (str(path_obj.resolve()), st.st_dev, st.st_ino) if st.st_size > 0 else None
    except OSError:
        return None


def ensure_space_schema(db: sqlite3.Connection, *, db_path: str | Path | None = None) -> None:
    ident = _db_identity(db, db_path)
    with _SPACE_SCHEMA_LOCK:
        if ident is not None and ident in _SPACE_SCHEMA_READY_KEYS:
            return
        db.executescript(_SPACE_SCHEMA_SQL)
        final_ident = _db_identity(db, db_path)
        if final_ident is not None:
            if len(_SPACE_SCHEMA_READY_KEYS) >= 256:
                _SPACE_SCHEMA_READY_KEYS.clear()
            _SPACE_SCHEMA_READY_KEYS.add(final_ident)


def display_title_without_extension(raw_name: str) -> str:
    cleaned = str(raw_name or "").strip()
    if not cleaned:
        return "未命名"
    p = Path(cleaned)
    if p.suffix.lower() in _KNOWN_EXTENSIONS:
        stem = p.stem.strip()
        if stem:
            return stem
    return cleaned


def _compact_plain_text(raw: str | None, limit: int = 180) -> str:
    text = strip_momo_choices_blocks(str(raw or "").replace("\r\n", "\n"))
    text = _MD_LINK_RE.sub(r"\1", text)
    lines = []
    for ln in text.splitlines():
        s = ln.strip()
        if not s or s.startswith("```") or s.startswith("---"):
            continue
        s = re.sub(r"^#{1,6}\s+", "", s)
        s = re.sub(r"^[-*+>]\s+", "", s)
        s = s.replace("**", "").replace("__", "").replace("`", "")
        s = " ".join(s.split()).strip()
        if s:
            lines.append(s)
        if sum(len(x) for x in lines) >= limit + 40:
            break
    joined = " ".join(lines).strip()
    if len(joined) <= limit:
        return joined
    return joined[: max(1, limit - 1)].rstrip() + "…"


def _extract_html_meta(raw_html: str) -> tuple[str | None, str | None, list[str]]:
    head = raw_html[:12_288]
    title = None
    if m := _HTML_TITLE_RE.search(head):
        t = " ".join(html.unescape(_HTML_TAG_RE.sub("", m.group(1))).split()).strip()
        if t:
            title = t[:120]
    desc = None
    if m := _HTML_DESC_RE.search(head):
        d = " ".join(html.unescape(m.group(1) or m.group(2) or "").split()).strip()
        if d:
            desc = d[:180]
    headings: list[str] = []
    for hm in _HTML_HEADING_RE.finditer(raw_html[:24_576]):
        h_txt = " ".join(html.unescape(_HTML_TAG_RE.sub("", hm.group(1))).split()).strip()
        if h_txt and h_txt not in headings:
            headings.append(h_txt[:60])
        if len(headings) >= 3:
            break
    return title, desc, headings


def _read_bounded_asset_text(asset_directory: Path | None, sha256: str | None, max_bytes: int = 24_576) -> str | None:
    if asset_directory is None or not sha256 or not _SHA256_RE.fullmatch(sha256):
        return None
    target = asset_directory / sha256
    try:
        if not target.is_file() or target.is_symlink():
            return None
        resolved = target.resolve()
        if resolved.parent != asset_directory.resolve():
            return None
        fd = os.open(resolved, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                return None
            with os.fdopen(fd, "rb") as fh:
                fd = None
                raw = fh.read(max_bytes)
        finally:
            if fd is not None:
                os.close(fd)
        if b"\x00" in raw:
            return None
        return raw.decode("utf-8", errors="ignore")
    except OSError:
        return None


def _is_plain_text_doc_attachment(att: dict[str, Any]) -> bool:
    """Allow disk excerpt extraction only for explicit plain-text documents (never PDF/Office/ZIP)."""
    ext = Path(str(att.get("name") or "")).suffix.lower()
    if ext in _PLAIN_TEXT_DOC_EXTENSIONS:
        return True
    if ext in _BINARY_DOC_EXTENSIONS or ext in _KNOWN_EXTENSIONS:
        return False
    mime = str(att.get("media_type") or "").split(";", 1)[0].strip().lower()
    return mime.startswith("text/") or "markdown" in mime or mime == "application/json"


def _cached_asset_summary(
    asset_directory: Path | None,
    sha256: str | None,
    item_type: str,
) -> Any:
    """Return content-addressed cached HTML meta or doc excerpt, avoiding repeat disk reads."""
    if asset_directory is None or not sha256 or not _SHA256_RE.fullmatch(sha256):
        return None
    cache_key = (str(asset_directory), sha256, item_type)
    with _ASSET_META_LOCK:
        if cache_key in _ASSET_META_CACHE:
            _ASSET_META_CACHE.move_to_end(cache_key)
            return _ASSET_META_CACHE[cache_key]

    max_bytes = 24_576 if item_type == "html" else 8_192
    raw_text = _read_bounded_asset_text(asset_directory, sha256, max_bytes=max_bytes)
    if raw_text is None:
        return None
    parsed: Any = _extract_html_meta(raw_text) if item_type == "html" else _compact_plain_text(raw_text, limit=180)
    with _ASSET_META_LOCK:
        _ASSET_META_CACHE[cache_key] = parsed
        _ASSET_META_CACHE.move_to_end(cache_key)
        while len(_ASSET_META_CACHE) > _ASSET_META_CACHE_MAX:
            _ASSET_META_CACHE.popitem(last=False)
    return parsed


def _classify_attachment(att: dict[str, Any]) -> tuple[str, str]:
    kind = str(att.get("kind") or "document").lower()
    mime = str(att.get("media_type") or "").lower()
    name = str(att.get("name") or "")
    ext = Path(name).suffix.lower()
    presentation = str(att.get("presentation") or "").lower()

    if kind == "image":
        return "image", "照片"
    if mime.startswith("video/") or ext in _VIDEO_EXTENSIONS:
        return "video", "视频"
    if "html" in mime or ext in _HTML_EXTENSIONS:
        if presentation == "story" or "周记" in name:
            return "html", "周记"
        if "原型" in name or "prototype" in name.lower():
            return "html", "原型"
        return "html", "交互页"
    if "markdown" in mime or ext in _MARKDOWN_EXTENSIONS or mime.startswith("text/") or ext in {".pdf", ".docx", ".csv", ".txt", ".json"}:
        return "doc", "文档"
    return "doc", "文件"


def _wire_attachment_summary(att: dict[str, Any]) -> dict[str, Any]:
    """Return a lightweight AgentAttachment summary without multi-MB inline Base64 previews."""
    out: dict[str, Any] = {}
    sha = att.get("asset_sha256")
    has_asset_sha = isinstance(sha, str) and bool(_SHA256_RE.fullmatch(sha))
    keys = ("id", "name", "kind", "media_type", "byte_count", "asset_sha256", "duration_seconds", "presentation")
    for key in keys:
        if att.get(key) is not None:
            out[key] = att[key]
    if not has_asset_sha:
        # Legacy inline-only attachments without content-addressed asset files retain bounded preview/payload.
        if att.get("preview") is not None:
            out["preview"] = att["preview"]
        if isinstance(att.get("text"), str) and len(att["text"].encode("utf-8")) <= 64 * 1024:
            out["text"] = att["text"]
        elif isinstance(att.get("data"), str) and len(att["data"]) <= 96 * 1024:
            out["data"] = att["data"]
    return out


def _encode_exif_normalized_jpeg(img_bytes_or_path: Path | bytes, max_edge: int = SPACE_THUMB_MAX_EDGE, quality: int = SPACE_THUMB_JPEG_QUALITY) -> bytes | None:
    try:
        from PIL import Image, ImageOps
    except Exception:
        return None
    try:
        opener = io.BytesIO(img_bytes_or_path) if isinstance(img_bytes_or_path, (bytes, bytearray)) else img_bytes_or_path
        with Image.open(opener) as raw_img:
            img = ImageOps.exif_transpose(raw_img)
            if img.mode in ("RGBA", "LA") or (img.mode == "P" and "transparency" in img.info):
                bg = Image.new("RGB", img.size, (242, 242, 244))
                rgba = img.convert("RGBA")
                bg.paste(rgba, mask=rgba.split()[-1])
                img = bg
            elif img.mode != "RGB":
                img = img.convert("RGB")
            img.thumbnail((max_edge, max_edge), Image.Resampling.LANCZOS)
            buf = io.BytesIO()
            img.save(buf, format="JPEG", quality=quality, optimize=True)
            data = buf.getvalue()
            return data if data else None
    except Exception:
        return None


def _generate_space_thumb_bytes(source: Path, media_type: str, fallback_preview_b64: str | None = None) -> bytes | None:
    import conversation_store

    if media_type.startswith("video/"):
        poster_bytes: bytes | None = None
        if fallback_preview_b64:
            try:
                poster_bytes = base64.b64decode(fallback_preview_b64, validate=False)
            except (ValueError, TypeError):
                poster_bytes = None
        if not poster_bytes:
            poster_bytes, _ = conversation_store._generate_video_preview_and_duration(source)
        if not poster_bytes:
            return None
        resized = _encode_exif_normalized_jpeg(poster_bytes)
        return resized or poster_bytes

    # Image path: Pillow with ImageOps.exif_transpose first so EXIF orientation is baked into pixels.
    encoded = _encode_exif_normalized_jpeg(source)
    if encoded:
        return encoded

    # Fallback (e.g. HEIC on macOS without pillow-heif): transcode via sips, then normalize orientation via Pillow.
    if sips := conversation_store._find_media_binary("sips"):
        try:
            with tempfile.TemporaryDirectory(prefix="momo-space-thumb-") as tmp:
                out = Path(tmp) / "thumb.jpg"
                proc = subprocess.run(
                    [sips, "-s", "format", "jpeg", "-s", "formatOptions", str(SPACE_THUMB_JPEG_QUALITY), "-Z", str(SPACE_THUMB_MAX_EDGE), str(source), "--out", str(out)],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    timeout=5,
                    check=False,
                )
                if proc.returncode == 0 and out.is_file():
                    raw_sips = out.read_bytes()
                    if raw_sips:
                        return _encode_exif_normalized_jpeg(raw_sips) or raw_sips
        except (OSError, subprocess.SubprocessError):
            pass
    return None


def find_attachment_preview_b64(db: sqlite3.Connection, sha256: str) -> str | None:
    """Look up a stored Base64 preview for a video/image asset when on-disk transcoding is unavailable."""
    if not _SHA256_RE.fullmatch(sha256):
        return None
    rows = db.execute(
        "SELECT attachments_json FROM messages "
        "WHERE attachments_json IS NOT NULL AND attachments_json != '' AND attachments_json != '[]' "
        "AND instr(attachments_json, ?) > 0 ORDER BY seq DESC LIMIT 5",
        (sha256,),
    ).fetchall()
    for row in rows:
        try:
            atts = json.loads(row["attachments_json"] or "[]")
        except (ValueError, TypeError):
            continue
        if not isinstance(atts, list):
            continue
        for att in atts:
            if isinstance(att, dict) and att.get("asset_sha256") == sha256 and isinstance(att.get("preview"), str) and att["preview"]:
                return att["preview"]
    return None


def ensure_space_thumbnail(
    asset_directory: Path,
    thumb_directory: Path,
    sha256: str,
    *,
    fallback_preview_b64: str | None = None,
) -> Path | None:
    """Generate (or reuse cached) 480px EXIF-normalized JPEG thumbnail for a content-addressed Space asset."""
    if not isinstance(sha256, str) or not _SHA256_RE.fullmatch(sha256):
        raise ValueError("Invalid thumbnail sha256")
    thumb_directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    thumb_root = thumb_directory.resolve()
    cached = thumb_directory / f"{sha256}.jpg"
    if cached.is_symlink():
        return None
    if cached.exists():
        resolved_cached = cached.resolve()
        try:
            if resolved_cached.parent == thumb_root and resolved_cached.is_file() and resolved_cached.stat().st_size > 0:
                return resolved_cached
        except OSError:
            pass

    source = asset_directory / sha256
    if not source.exists() or source.is_symlink():
        return None
    resolved_source = source.resolve()
    if resolved_source.parent != asset_directory.resolve() or not resolved_source.is_file():
        return None

    import conversation_store

    media_type = conversation_store.sniff_attachment_media_type(resolved_source)
    if not (media_type.startswith("image/") or media_type.startswith("video/")):
        if not fallback_preview_b64:
            return None
        media_type = "video/mp4"

    thumb_bytes = _generate_space_thumb_bytes(resolved_source, media_type, fallback_preview_b64=fallback_preview_b64)
    if not thumb_bytes:
        return None

    fd, tmp_name = tempfile.mkstemp(prefix=".thumb-", suffix=".jpg", dir=thumb_root)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "wb") as handle:
            handle.write(thumb_bytes)
        os.replace(tmp_name, thumb_root / f"{sha256}.jpg")
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise
    return thumb_root / f"{sha256}.jpg"


def fetch_space_rows(
    db: sqlite3.Connection,
    *,
    limit: int = DEFAULT_SPACE_LIMIT,
    cursor: str | None = None,
    etag: str | None = None,
    db_path: str | Path | None = None,
) -> dict[str, Any]:
    """Run all SQLite queries on the DB-owning thread so disk hydration can safely run off-thread."""
    ensure_space_schema(db, db_path=db_path)
    capped = max(1, min(MAX_SPACE_LIMIT, int(limit)))
    decode_space_cursor(cursor)
    resolved_etag = etag or compute_space_etag(db, limit=capped, cursor=cursor, db_path=db_path)

    stars = {
        str(r["item_id"]): float(r["starred_at"])
        for r in db.execute("SELECT item_id, starred_at FROM space_stars").fetchall()
    }

    # Scan a consistent bounded window via the `messages_with_attachments` partial index so
    # deduplication, total_count, and cursor pagination remain 100% deterministic across pages.
    max_msg_rows = 2000
    msg_rows = [
        {
            "id": str(r["id"]),
            "role": str(r["role"]),
            "content": r["content"],
            "attachments_json": r["attachments_json"] or "[]",
            "created_at": float(r["created_at"] or 0.0),
        }
        for r in db.execute(
            "SELECT id, role, content, attachments_json, created_at "
            "FROM messages "
            "WHERE attachments_json IS NOT NULL AND attachments_json != '' AND attachments_json != '[]' "
            "ORDER BY seq DESC LIMIT ?",
            (max_msg_rows,),
        ).fetchall()
    ]

    note_limit = max(capped * 4, 500)
    note_rows = [
        {
            "id": str(r["id"]),
            "kind": str(r["kind"]),
            "source": str(r["source"]),
            "title": str(r["title"] or "未命名"),
            "content": str(r["content"] or ""),
            "message_id": str(r["message_id"]) if r["message_id"] else None,
            "created_at": float(r["created_at"] or 0.0),
        }
        for r in db.execute(
            "SELECT id, kind, source, title, content, message_id, created_at, updated_at "
            "FROM space_notes ORDER BY updated_at DESC LIMIT ?",
            (note_limit,),
        ).fetchall()
    ]
    return {"stars": stars, "msg_rows": msg_rows, "note_rows": note_rows, "etag": resolved_etag}


def _hydrate_page_item_excerpts(
    page: list[dict[str, Any]],
    pending_disk_meta: dict[str, tuple[dict[str, Any], str | None]],
    asset_directory: Path | None,
) -> None:
    """Hydrate HTML/text disk excerpts only for items actually selected into the current page."""
    if not pending_disk_meta:
        return
    for built in page:
        meta_entry = pending_disk_meta.get(built["id"])
        if meta_entry is None:
            continue
        att, valid_sha = meta_entry
        item_type = built["item_type"]
        title = built["title"]
        excerpt = built["excerpt"]
        preview_lines: list[str] = []

        if item_type == "html":
            if isinstance(att.get("text"), str):
                html_meta = _extract_html_meta(att["text"])
            else:
                html_meta = _cached_asset_summary(asset_directory, valid_sha, "html")
            if html_meta is not None:
                html_title, html_desc, headings = html_meta
                if html_desc:
                    excerpt = html_desc
                elif not excerpt and html_title:
                    excerpt = html_title
                preview_lines = list(headings[:3])
                if not preview_lines and html_title and html_title != title:
                    preview_lines = [html_title]
        elif item_type == "doc":
            if isinstance(att.get("text"), str):
                doc_excerpt = _compact_plain_text(att["text"], limit=180)
            elif _is_plain_text_doc_attachment(att):
                doc_excerpt = _cached_asset_summary(asset_directory, valid_sha, "doc")
            else:
                doc_excerpt = None
            if doc_excerpt:
                excerpt = doc_excerpt

        built["excerpt"] = excerpt
        built["preview_lines"] = preview_lines


def build_space_snapshot(
    raw: dict[str, Any],
    *,
    asset_directory: Path | None = None,
    limit: int = DEFAULT_SPACE_LIMIT,
    cursor: str | None = None,
) -> dict[str, Any]:
    capped = max(1, min(MAX_SPACE_LIMIT, int(limit)))
    decoded_cursor = decode_space_cursor(cursor)
    stars: dict[str, float] = raw["stars"]
    items: list[dict[str, Any]] = []
    seen_ids: set[str] = set()
    seen_dedup_index: dict[tuple[str, str], int] = {}
    pending_disk_meta: dict[str, tuple[dict[str, Any], str | None]] = {}

    # 1) Auto-collected bidirectional chat attachments (user + assistant), newest first.
    for row in raw["msg_rows"]:
        try:
            atts = json.loads(row["attachments_json"] or "[]")
        except (ValueError, TypeError):
            continue
        if not isinstance(atts, list):
            continue
        msg_id = str(row["id"])
        source = "user" if str(row["role"]) == "user" else "momo"
        created_at = float(row["created_at"] or 0.0)
        msg_excerpt = _compact_plain_text(row["content"], limit=140)

        for idx, att in enumerate(atts):
            if not isinstance(att, dict) or att.get("recording") is not None:
                continue
            raw_att_id = str(att.get("id") or "").strip()
            item_id = f"att:{raw_att_id.lower()}" if raw_att_id else f"att:{msg_id}:{idx}"
            if item_id in seen_ids:
                continue
            seen_ids.add(item_id)

            item_type, badge = _classify_attachment(att)
            title = display_title_without_extension(str(att.get("name") or ""))
            sha_raw = att.get("asset_sha256")
            valid_sha = sha_raw if (isinstance(sha_raw, str) and _SHA256_RE.fullmatch(sha_raw)) else None
            is_starred = item_id in stars
            dedup_key = (valid_sha, "" if item_type in ("image", "video") else title) if valid_sha else None
            if dedup_key is not None and dedup_key in seen_dedup_index:
                prev_idx = seen_dedup_index[dedup_key]
                # Keep newest copy; only swap if the older duplicate was explicitly starred while the newer wasn't.
                if not is_starred or items[prev_idx]["starred"]:
                    continue

            thumb_sha = valid_sha if item_type in ("image", "video") else None
            built = {
                "id": item_id,
                "item_type": item_type,
                "badge": badge,
                "source": source,
                "title": title,
                "excerpt": msg_excerpt,
                "preview_lines": [],
                "starred": is_starred,
                "created_at": created_at,
                "message_id": msg_id,
                "attachment": _wire_attachment_summary(att),
                "thumb_sha256": thumb_sha,
                "content": None,
                "is_chat_snippet": False,
            }
            if item_type in ("html", "doc"):
                pending_disk_meta[item_id] = (att, valid_sha)
            if dedup_key is not None and dedup_key in seen_dedup_index:
                replaced_id = items[seen_dedup_index[dedup_key]]["id"]
                pending_disk_meta.pop(replaced_id, None)
                items[seen_dedup_index[dedup_key]] = built
            else:
                if dedup_key is not None:
                    seen_dedup_index[dedup_key] = len(items)
                items.append(built)

    # 2) Curated chat text snippets & manually created notes/docs.
    for row in raw["note_rows"]:
        item_id = str(row["id"])
        if item_id in seen_ids:
            continue
        seen_ids.add(item_id)
        kind = "doc" if str(row["kind"]) == "doc" else "note"
        source = "momo" if str(row["source"]) == "momo" else "user"
        msg_id = str(row["message_id"]) if row["message_id"] else None
        is_snippet = item_id.startswith("msg:")
        if is_snippet:
            badge = "MoMo 摘录" if source == "momo" else "聊天摘录"
        else:
            badge = "文档" if kind == "doc" else "笔记"
        content = str(row["content"] or "")
        items.append({
            "id": item_id,
            "item_type": kind,
            "badge": badge,
            "source": source,
            "title": str(row["title"] or "未命名"),
            "excerpt": _compact_plain_text(content, limit=180),
            "preview_lines": [],
            "starred": item_id in stars,
            "created_at": float(row["created_at"] or 0.0),
            "message_id": msg_id,
            "attachment": None,
            "thumb_sha256": None,
            "content": content,
            "is_chat_snippet": is_snippet,
        })

    items.sort(key=lambda it: (round(float(it.get("created_at") or 0.0), 6), str(it.get("id") or "")), reverse=True)
    total_count = len(items)

    if decoded_cursor is not None:
        cursor_ts, cursor_id = decoded_cursor
        items = [
            it for it in items
            if (round(float(it.get("created_at") or 0.0), 6), str(it.get("id") or "")) < (cursor_ts, cursor_id)
        ]

    has_more = len(items) > capped
    page = items[:capped]
    _hydrate_page_item_excerpts(page, pending_disk_meta, asset_directory)
    next_cursor = encode_space_cursor(page[-1]["created_at"], page[-1]["id"]) if (has_more and page) else None

    return {
        "items": page,
        "starred_ids": sorted(stars.keys()),
        "next_cursor": next_cursor,
        "has_more": has_more,
        "total_count": total_count,
        "etag": raw.get("etag"),
        "server_ts": time.time(),
    }


def list_space_items(
    db: sqlite3.Connection,
    *,
    asset_directory: Path | None = None,
    limit: int = DEFAULT_SPACE_LIMIT,
    cursor: str | None = None,
    db_path: str | Path | None = None,
) -> dict[str, Any]:
    raw = fetch_space_rows(db, limit=limit, cursor=cursor, db_path=db_path)
    return build_space_snapshot(raw, asset_directory=asset_directory, limit=limit, cursor=cursor)


def _derive_snippet_title(text: str) -> str:
    compact = _compact_plain_text(text, limit=48)
    if not compact:
        return "聊天摘录"
    first_clause = re.split(r"[。！？\n]", compact, maxsplit=1)[0].strip()
    candidate = first_clause if len(first_clause) >= 4 else compact
    return candidate if len(candidate) <= 22 else candidate[:21].rstrip() + "…"


def _canonical_message_id(raw_id: str) -> str:
    t = raw_id.strip()
    if t.endswith(":user"):
        try:
            return "user-" + str(uuid.UUID(t[:-5]))
        except ValueError:
            pass
    return t


def _normalize_space_item_id(raw_id: str) -> str:
    if not isinstance(raw_id, str):
        raise ValueError("Invalid Space item_id")
    cleaned = raw_id.strip()
    if not _SPACE_ITEM_ID_RE.fullmatch(cleaned):
        raise ValueError("Invalid Space item_id")
    prefix, rest = cleaned.split(":", 1)
    if prefix == "msg":
        canon = _canonical_message_id(rest)
        if not canon:
            raise ValueError("Invalid Space item_id")
        return f"msg:{canon}"
    if prefix == "att":
        try:
            return f"att:{uuid.UUID(rest)}"
        except ValueError:
            return cleaned
    return cleaned


def set_space_star(
    db: sqlite3.Connection,
    *,
    item_id: str,
    starred: bool,
    message_id: str | None = None,
    title: str | None = None,
    content: str | None = None,
    source: str | None = None,
    origin_op_id: str | None = None,
    db_path: str | Path | None = None,
) -> dict[str, Any]:
    ensure_space_schema(db, db_path=db_path)
    clean_id = _normalize_space_item_id(item_id)
    clean_op_id = _clean_origin_op_id(origin_op_id)
    if type(starred) is not bool:
        raise ValueError("starred must be boolean")
    if message_id is not None:
        if not isinstance(message_id, str) or len(message_id) > 250 or any(ord(c) < 0x20 for c in message_id):
            raise ValueError("Invalid message_id")
    if title is not None:
        if not isinstance(title, str) or "\0" in title:
            raise ValueError("Invalid title")
    if content is not None:
        if not isinstance(content, str) or "\0" in content:
            raise ValueError("Invalid content")
    if source is not None:
        if not isinstance(source, str) or source not in ("user", "momo"):
            raise ValueError("Invalid source")
    now = time.time()

    with db:
        if clean_id.startswith("msg:"):
            if message_id is not None and message_id.strip():
                param_clean_id = _normalize_space_item_id(f"msg:{message_id.strip()}")
                if param_clean_id != clean_id:
                    raise ValueError("message_id does not match item_id")
            canonical_msg_id = clean_id[4:]
            if starred:
                row = db.execute("SELECT id, role, content FROM messages WHERE id=?", (canonical_msg_id,)).fetchone()
                resolved_source = ("user" if row["role"] == "user" else "momo") if row is not None else ("momo" if source == "momo" else "user")
                resolved_content = str(row["content"] or "").strip() if row is not None and str(row["content"] or "").strip() else str(content or "").strip()
                if not resolved_content:
                    raise ValueError("Cannot star empty message")
                if len(resolved_content.encode("utf-8")) > MAX_SPACE_NOTE_BYTES:
                    resolved_content = resolved_content[:64_000]
                resolved_title = str(title or "").strip()[:MAX_SPACE_TITLE_CHARS] or _derive_snippet_title(resolved_content)
                db.execute(
                    "INSERT INTO space_notes(id, kind, source, title, content, message_id, created_at, updated_at) "
                    "VALUES(?, 'note', ?, ?, ?, ?, ?, ?) "
                    "ON CONFLICT(id) DO UPDATE SET title=excluded.title, content=excluded.content, updated_at=excluded.updated_at",
                    (clean_id, resolved_source, resolved_title, resolved_content, canonical_msg_id, now, now),
                )
                db.execute(
                    "INSERT OR REPLACE INTO space_stars(item_id, starred_at) VALUES(?, ?)",
                    (clean_id, now),
                )
            else:
                db.execute("DELETE FROM space_stars WHERE item_id=?", (clean_id,))
                db.execute("DELETE FROM space_notes WHERE id=?", (clean_id,))
        elif clean_id.startswith("note:"):
            if starred:
                if db.execute("SELECT 1 FROM space_notes WHERE id=?", (clean_id,)).fetchone() is None:
                    raise LookupError("Space note not found")
                db.execute(
                    "INSERT OR REPLACE INTO space_stars(item_id, starred_at) VALUES(?, ?)",
                    (clean_id, now),
                )
            else:
                db.execute("DELETE FROM space_stars WHERE item_id=?", (clean_id,))
        else:
            if starred:
                db.execute(
                    "INSERT OR REPLACE INTO space_stars(item_id, starred_at) VALUES(?, ?)",
                    (clean_id, now),
                )
            else:
                db.execute("DELETE FROM space_stars WHERE item_id=?", (clean_id,))
        _bump_space_rev(db)

    starred_ids = sorted(str(r[0]) for r in db.execute("SELECT item_id FROM space_stars").fetchall())
    etag = compute_space_etag(db, limit=DEFAULT_SPACE_LIMIT, db_path=db_path)
    return {
        "ok": True,
        "item_id": clean_id,
        "starred": starred,
        "starred_ids": starred_ids,
        "etag": etag,
        "origin_op_id": clean_op_id,
        "server_ts": now,
    }


def create_space_note(
    db: sqlite3.Connection,
    *,
    kind: str = "note",
    title: str,
    content: str = "",
    origin_op_id: str | None = None,
    db_path: str | Path | None = None,
) -> dict[str, Any]:
    ensure_space_schema(db, db_path=db_path)
    clean_op_id = _clean_origin_op_id(origin_op_id)
    clean_kind = str(kind or "note").strip().lower()
    if clean_kind not in ("note", "doc"):
        raise ValueError("kind must be 'note' or 'doc'")
    clean_title = str(title or "").strip()
    if not clean_title or "\0" in clean_title:
        raise ValueError("title is required")
    if len(clean_title) > MAX_SPACE_TITLE_CHARS:
        clean_title = clean_title[:MAX_SPACE_TITLE_CHARS]
    clean_content = str(content or "").replace("\r\n", "\n")
    if "\0" in clean_content:
        raise ValueError("content contains invalid characters")
    if len(clean_content.encode("utf-8")) > MAX_SPACE_NOTE_BYTES:
        raise ValueError("content exceeds maximum size")
    if not clean_content.strip():
        clean_content = clean_title

    item_id = f"note:{uuid.uuid4().hex[:16]}"
    now = time.time()
    with db:
        db.execute(
            "INSERT INTO space_notes(id, kind, source, title, content, message_id, created_at, updated_at) "
            "VALUES(?, ?, 'user', ?, ?, NULL, ?, ?)",
            (item_id, clean_kind, clean_title, clean_content, now, now),
        )
        _bump_space_rev(db)
    etag = compute_space_etag(db, limit=DEFAULT_SPACE_LIMIT, db_path=db_path)
    return {
        "ok": True,
        "item": {
            "id": item_id,
            "item_type": clean_kind,
            "badge": "文档" if clean_kind == "doc" else "笔记",
            "source": "user",
            "title": clean_title,
            "excerpt": _compact_plain_text(clean_content, limit=180),
            "preview_lines": [],
            "starred": False,
            "created_at": now,
            "message_id": None,
            "attachment": None,
            "thumb_sha256": None,
            "content": clean_content,
            "is_chat_snippet": False,
        },
        "etag": etag,
        "origin_op_id": clean_op_id,
        "server_ts": now,
    }


def delete_space_note(
    db: sqlite3.Connection,
    *,
    item_id: str,
    origin_op_id: str | None = None,
    db_path: str | Path | None = None,
) -> dict[str, Any]:
    ensure_space_schema(db, db_path=db_path)
    clean_id = _normalize_space_item_id(item_id)
    clean_op_id = _clean_origin_op_id(origin_op_id)
    if not clean_id.startswith("note:"):
        raise ValueError("Only manual Space notes can be deleted")
    with db:
        cur = db.execute("DELETE FROM space_notes WHERE id=?", (clean_id,))
        db.execute("DELETE FROM space_stars WHERE item_id=?", (clean_id,))
        if cur.rowcount > 0:
            _bump_space_rev(db)
    etag = compute_space_etag(db, limit=DEFAULT_SPACE_LIMIT, db_path=db_path)
    return {
        "ok": True,
        "item_id": clean_id,
        "deleted": cur.rowcount > 0,
        "etag": etag,
        "origin_op_id": clean_op_id,
        "server_ts": time.time(),
    }


def _validate_memories_dir(data_dir: Path) -> Path:
    base_dir = Path(data_dir).resolve()
    raw_memories = Path(data_dir) / "memories"
    if raw_memories.is_symlink():
        # MoMoMemory legitimately links `<data>/memories -> hermes/memories` or `profile/memories`.
        # Only allow those exact internal targets; reject every other or escaping symlink before mkdir/lock.
        allowed_internal = (base_dir / "hermes" / "memories", base_dir / "profile" / "memories")
        resolved = raw_memories.resolve()
        if resolved not in allowed_internal:
            raise ValueError("memories directory cannot be a symlink")
        if resolved.parent.is_symlink() or resolved.is_symlink():
            raise ValueError("memories directory cannot be a symlink")
        if os.path.lexists(resolved) and not resolved.is_dir():
            raise ValueError("memories path is not a directory")
        return resolved
    if os.path.lexists(raw_memories) and not raw_memories.is_dir():
        raise ValueError("memories path is not a directory")
    memories_dir = raw_memories.resolve()
    if memories_dir != base_dir / "memories":
        raise ValueError("Invalid memories directory path")
    return memories_dir


def _resolve_preferences_path(data_dir: Path) -> Path:
    memories_dir = _validate_memories_dir(data_dir)
    target = memories_dir / "PROACTIVE_PREFERENCES.md"
    if target.is_symlink():
        raise ValueError("PROACTIVE_PREFERENCES.md cannot be a symlink")
    if os.path.lexists(target) and not target.is_file():
        raise ValueError("PROACTIVE_PREFERENCES.md is not a regular file")
    if target.parent.resolve() != memories_dir:
        raise ValueError("Invalid preferences path")
    return target


@contextmanager
def _notebooks_file_lock(data_dir: Path, *, create_dir: bool = False):
    """Coordinate with `MoMoMemory` / `chat_feedback_store` via `memories/.notebooks.lock`."""
    with _PROFILE_PREFS_LOCK:
        # Validate memories dir & preferences target BEFORE touching the filesystem or creating lock files.
        target = _resolve_preferences_path(data_dir)
        memories_dir = target.parent
        if create_dir:
            memories_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
            target = _resolve_preferences_path(data_dir)
            memories_dir = target.parent
        if not memories_dir.is_dir():
            yield target
            return
        lock_path = memories_dir / ".notebooks.lock"
        if lock_path.is_symlink():
            raise ValueError(".notebooks.lock cannot be a symlink")
        flags = os.O_RDWR | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0)
        try:
            fd = os.open(lock_path, flags, 0o600)
        except OSError as exc:
            if exc.errno == errno.ELOOP:
                raise ValueError(".notebooks.lock cannot be a symlink") from exc
            raise
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise ValueError(".notebooks.lock must be a regular file")
            os.fchmod(fd, 0o600)
            fcntl.flock(fd, fcntl.LOCK_EX)
            yield target
        finally:
            os.close(fd)


def earliest_conversation_timestamp(db: sqlite3.Connection | None) -> float | None:
    if db is None:
        return None
    earliest: float | None = None
    for query in ("SELECT min(created) FROM identity", "SELECT min(created_at) FROM messages WHERE created_at > 0"):
        try:
            row = db.execute(query).fetchone()
            if row and row[0] and float(row[0]) > 0:
                val = float(row[0])
                earliest = val if earliest is None else min(earliest, val)
        except sqlite3.Error:
            pass
    return earliest


def _compute_profile_stats(
    data_dir: Path,
    db: sqlite3.Connection | None = None,
    *,
    earliest_db_ts: float | None = None,
) -> tuple[int, int]:
    now = time.time()
    earliest = now
    db_ts = earliest_db_ts if earliest_db_ts is not None else earliest_conversation_timestamp(db)
    if db_ts is not None and db_ts > 0:
        earliest = min(earliest, db_ts)

    try:
        memories_dir = _validate_memories_dir(data_dir)
    except ValueError:
        memories_dir = None
    memory_count = 0
    if memories_dir is not None and memories_dir.is_dir():
        for root, dirs, files in os.walk(memories_dir, followlinks=False):
            dirs[:] = [d for d in dirs if not d.startswith(".")]
            for fn in files:
                if fn.startswith(".") or not fn.lower().endswith(".md"):
                    continue
                memory_count += 1
                try:
                    st = os.stat(Path(root) / fn)
                    if st.st_mtime > 0:
                        earliest = min(earliest, st.st_mtime)
                except OSError:
                    pass

    companion_days = max(1, int((now - earliest) // 86400) + 1)
    return companion_days, memory_count


def read_profile_preferences(
    data_dir: Path,
    db: sqlite3.Connection | None = None,
    *,
    earliest_db_ts: float | None = None,
) -> dict[str, Any]:
    is_default = False
    updated_at: float | None = None
    content = ""
    with _notebooks_file_lock(data_dir, create_dir=False) as target:
        fd: int | None = None
        try:
            fd = os.open(target, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
        except FileNotFoundError:
            fd = None
        except OSError as exc:
            if exc.errno == errno.ELOOP:
                raise ValueError("PROACTIVE_PREFERENCES.md cannot be a symlink") from exc
            fd = None
        if fd is not None:
            try:
                st = os.fstat(fd)
                if not stat.S_ISREG(st.st_mode):
                    raise ValueError("PROACTIVE_PREFERENCES.md must be a regular file")
                with os.fdopen(fd, "rb") as fh:
                    fd = None
                    raw = fh.read()
                content = raw.decode("utf-8", errors="replace")
                updated_at = float(st.st_mtime)
            except OSError:
                content = ""
            finally:
                if fd is not None:
                    os.close(fd)
    if not content.strip():
        content = DEFAULT_PROFILE_PREFERENCES_MARKDOWN
        is_default = True
        if updated_at is None:
            updated_at = time.time()

    companion_days, memory_count = _compute_profile_stats(data_dir, db, earliest_db_ts=earliest_db_ts)
    return {
        "path": "PROACTIVE_PREFERENCES.md",
        "content": content,
        "updated_at": updated_at,
        "companion_days": companion_days,
        "memory_count": memory_count,
        "is_default": is_default,
    }


def write_profile_preferences(
    data_dir: Path,
    content: str,
    db: sqlite3.Connection | None = None,
    *,
    earliest_db_ts: float | None = None,
) -> dict[str, Any]:
    if not isinstance(content, str):
        raise ValueError("content must be a string")
    if "\0" in content:
        raise ValueError("content cannot contain NUL bytes")
    normalized = content.replace("\r\n", "\n")
    encoded = normalized.encode("utf-8")
    if len(encoded) > MAX_PREFERENCES_BYTES:
        raise ValueError("Preferences document exceeds 256 KB limit")
    if not normalized.strip():
        raise ValueError("Preferences document cannot be empty")

    with _notebooks_file_lock(data_dir, create_dir=True) as target:
        fd, tmp_name = tempfile.mkstemp(prefix=".prefs-", suffix=".tmp", dir=target.parent)
        try:
            with os.fdopen(fd, "wb") as handle:
                os.fchmod(handle.fileno(), 0o600)
                handle.write(encoded)
                handle.flush()
                updated_at = float(os.fstat(handle.fileno()).st_mtime)
            os.replace(tmp_name, target)
        except BaseException:
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
            raise

    companion_days, memory_count = _compute_profile_stats(data_dir, db, earliest_db_ts=earliest_db_ts)
    return {
        "ok": True,
        "path": "PROACTIVE_PREFERENCES.md",
        "content": normalized,
        "updated_at": updated_at,
        "companion_days": companion_days,
        "memory_count": memory_count,
        "is_default": False,
    }

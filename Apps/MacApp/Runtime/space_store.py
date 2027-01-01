"""Space gallery auto-ingestion, star curation, manual notes, and Profile preferences Markdown I/O."""
from __future__ import annotations

from collections import OrderedDict
from contextlib import contextmanager
import fcntl
import html
import json
import os
import re
import sqlite3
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
DEFAULT_SPACE_LIMIT = 200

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
        with open(resolved, "rb") as fh:
            raw = fh.read(max_bytes)
        return raw.decode("utf-8", errors="ignore")
    except OSError:
        return None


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
    """Return an AgentAttachment-compatible dict without multi-MB inline payloads."""
    out: dict[str, Any] = {}
    for key in ("id", "name", "kind", "media_type", "byte_count", "asset_sha256", "preview", "duration_seconds", "presentation"):
        if att.get(key) is not None:
            out[key] = att[key]
    if not out.get("asset_sha256"):
        if isinstance(att.get("text"), str) and len(att["text"].encode("utf-8")) <= 64 * 1024:
            out["text"] = att["text"]
        elif isinstance(att.get("data"), str) and len(att["data"]) <= 96 * 1024:
            out["data"] = att["data"]
    return out


def fetch_space_rows(
    db: sqlite3.Connection,
    *,
    limit: int = DEFAULT_SPACE_LIMIT,
    db_path: str | Path | None = None,
) -> dict[str, Any]:
    """Run all SQLite queries on the DB-owning thread so disk hydration can safely run off-thread."""
    ensure_space_schema(db, db_path=db_path)
    capped = max(1, min(MAX_SPACE_LIMIT, int(limit)))

    stars = {
        str(r["item_id"]): float(r["starred_at"])
        for r in db.execute("SELECT item_id, starred_at FROM space_stars").fetchall()
    }

    # Paginate boundedly using the `messages_with_attachments` partial index so messages
    # carrying only recording references do not starve real Space attachments.
    msg_rows: list[dict[str, Any]] = []
    valid_attachment_estimate = 0
    before_seq: int | None = None
    for _page in range(3):
        if before_seq is None:
            batch = db.execute(
                "SELECT seq, id, role, content, attachments_json, created_at "
                "FROM messages "
                "WHERE attachments_json IS NOT NULL AND attachments_json != '' AND attachments_json != '[]' "
                "ORDER BY seq DESC LIMIT ?",
                (capped,),
            ).fetchall()
        else:
            batch = db.execute(
                "SELECT seq, id, role, content, attachments_json, created_at "
                "FROM messages "
                "WHERE attachments_json IS NOT NULL AND attachments_json != '' AND attachments_json != '[]' "
                "AND seq < ? "
                "ORDER BY seq DESC LIMIT ?",
                (before_seq, capped),
            ).fetchall()
        if not batch:
            break
        for r in batch:
            atts_raw = r["attachments_json"] or "[]"
            msg_rows.append({
                "id": str(r["id"]),
                "role": str(r["role"]),
                "content": r["content"],
                "attachments_json": atts_raw,
                "created_at": float(r["created_at"] or 0.0),
            })
            if '"recording"' not in atts_raw:
                valid_attachment_estimate += 1
        before_seq = int(batch[-1]["seq"])
        if len(batch) < capped or valid_attachment_estimate >= capped:
            break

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
            (capped,),
        ).fetchall()
    ]
    return {"stars": stars, "msg_rows": msg_rows, "note_rows": note_rows}


def build_space_snapshot(
    raw: dict[str, Any],
    *,
    asset_directory: Path | None = None,
    limit: int = DEFAULT_SPACE_LIMIT,
) -> dict[str, Any]:
    capped = max(1, min(MAX_SPACE_LIMIT, int(limit)))
    stars: dict[str, float] = raw["stars"]
    items: list[dict[str, Any]] = []
    seen_ids: set[str] = set()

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
            excerpt = msg_excerpt
            preview_lines: list[str] = []

            if item_type == "html":
                if isinstance(att.get("text"), str):
                    html_meta = _extract_html_meta(att["text"])
                else:
                    html_meta = _cached_asset_summary(asset_directory, att.get("asset_sha256"), "html")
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
                else:
                    doc_excerpt = _cached_asset_summary(asset_directory, att.get("asset_sha256"), "doc")
                if doc_excerpt:
                    excerpt = doc_excerpt

            items.append({
                "id": item_id,
                "item_type": item_type,
                "badge": badge,
                "source": source,
                "title": title,
                "excerpt": excerpt,
                "preview_lines": preview_lines,
                "starred": item_id in stars,
                "created_at": created_at,
                "message_id": msg_id,
                "attachment": _wire_attachment_summary(att),
                "content": None,
                "is_chat_snippet": False,
            })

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
            "content": content,
            "is_chat_snippet": is_snippet,
        })

    items.sort(key=lambda it: (float(it.get("created_at") or 0.0), str(it.get("id") or "")), reverse=True)
    if len(items) > capped:
        items = items[:capped]

    return {
        "items": items,
        "starred_ids": sorted(stars.keys()),
        "server_ts": time.time(),
    }


def list_space_items(
    db: sqlite3.Connection,
    *,
    asset_directory: Path | None = None,
    limit: int = DEFAULT_SPACE_LIMIT,
    db_path: str | Path | None = None,
) -> dict[str, Any]:
    raw = fetch_space_rows(db, limit=limit, db_path=db_path)
    return build_space_snapshot(raw, asset_directory=asset_directory, limit=limit)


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
    db_path: str | Path | None = None,
) -> dict[str, Any]:
    ensure_space_schema(db, db_path=db_path)
    clean_id = _normalize_space_item_id(item_id)
    if type(starred) is not bool:
        raise ValueError("starred must be boolean")
    now = time.time()

    with db:
        if clean_id.startswith("msg:"):
            raw_msg = message_id if isinstance(message_id, str) and message_id.strip() else clean_id[4:]
            canonical_msg_id = _canonical_message_id(raw_msg)
            if not canonical_msg_id or any(c in canonical_msg_id for c in ("\n", "\r", "\0")):
                raise ValueError("Invalid message_id")
            clean_id = f"msg:{canonical_msg_id}"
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

    starred_ids = sorted(str(r[0]) for r in db.execute("SELECT item_id FROM space_stars").fetchall())
    return {
        "ok": True,
        "item_id": clean_id,
        "starred": starred,
        "starred_ids": starred_ids,
        "server_ts": now,
    }


def create_space_note(
    db: sqlite3.Connection,
    *,
    kind: str = "note",
    title: str,
    content: str = "",
    db_path: str | Path | None = None,
) -> dict[str, Any]:
    ensure_space_schema(db, db_path=db_path)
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
            "content": clean_content,
            "is_chat_snippet": False,
        },
        "server_ts": now,
    }


def delete_space_note(
    db: sqlite3.Connection,
    *,
    item_id: str,
    db_path: str | Path | None = None,
) -> dict[str, Any]:
    ensure_space_schema(db, db_path=db_path)
    if not isinstance(item_id, str) or not item_id.strip().startswith("note:"):
        raise ValueError("Only manual Space notes can be deleted")
    clean_id = item_id.strip()
    with db:
        cur = db.execute("DELETE FROM space_notes WHERE id=?", (clean_id,))
        db.execute("DELETE FROM space_stars WHERE item_id=?", (clean_id,))
    return {"ok": True, "item_id": clean_id, "deleted": cur.rowcount > 0, "server_ts": time.time()}


@contextmanager
def _notebooks_file_lock(memories_dir: Path, *, create_dir: bool = False):
    """Coordinate with `MoMoMemory` / `chat_feedback_store` via `memories/.notebooks.lock`."""
    with _PROFILE_PREFS_LOCK:
        if create_dir:
            memories_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        if not memories_dir.is_dir():
            yield
            return
        lock_path = memories_dir / ".notebooks.lock"
        fd = os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            os.fchmod(fd, 0o600)
            fcntl.flock(fd, fcntl.LOCK_EX)
            yield
        finally:
            os.close(fd)


def _resolve_preferences_path(data_dir: Path) -> Path:
    raw_memories = Path(data_dir) / "memories"
    if raw_memories.is_symlink():
        raise ValueError("memories directory cannot be a symlink")
    memories_dir = raw_memories.resolve()
    target = memories_dir / "PROACTIVE_PREFERENCES.md"
    if target.is_symlink():
        raise ValueError("PROACTIVE_PREFERENCES.md cannot be a symlink")
    if target.parent.resolve() != memories_dir:
        raise ValueError("Invalid preferences path")
    return target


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

    memories_dir = Path(data_dir) / "memories"
    memory_count = 0
    if memories_dir.is_dir():
        for root, dirs, files in os.walk(memories_dir):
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
    memories_dir = Path(data_dir) / "memories"
    is_default = False
    updated_at: float | None = None
    content = ""
    with _notebooks_file_lock(memories_dir, create_dir=False):
        target = _resolve_preferences_path(data_dir)
        if target.is_file():
            try:
                content = target.read_text(encoding="utf-8")
                updated_at = float(target.stat().st_mtime)
            except OSError:
                content = ""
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

    memories_dir = Path(data_dir) / "memories"
    with _notebooks_file_lock(memories_dir, create_dir=True):
        target = _resolve_preferences_path(data_dir)
        fd, tmp_name = tempfile.mkstemp(prefix=".prefs-", suffix=".tmp", dir=memories_dir)
        try:
            os.fchmod(fd, 0o600)
            with os.fdopen(fd, "wb") as handle:
                handle.write(encoded)
                handle.flush()
            os.replace(tmp_name, target)
        except BaseException:
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
            raise
        updated_at = float(target.stat().st_mtime)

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

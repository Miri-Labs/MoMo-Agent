"""Rebuildable local retrieval over Markdown notes and unified StreamStore events (O(delta) FTS5)."""
from __future__ import annotations

from collections import defaultdict
from contextlib import closing, contextmanager
import json
import os
from pathlib import Path
import re
import sqlite3
import unicodedata
from typing import Sequence

from context_store import Conflict, ContextStore, canonical, digest
from momo_memory import MoMoMemory, _file_lock
from stream_migration import migrate_legacy_stores_to_streams
from stream_store import (
    ALL_EGRESS_POLICIES,
    CLOUD_EGRESS_ALLOWED,
    EgressPolicy,
    StreamStore,
    VALID_MODALITIES,
    _validate_egress_allowed,
)
from streams.chat import reconcile_chat_messages
from transcript_speakers import classify_transcript_span

KINDS = ("note", "recording", "chat", "connector", *sorted(VALID_MODALITIES))
CHUNK_SIZE = 1200
CHUNK_OVERLAP = 160
_INDEX_SCHEMA_VERSION = 2
_SCHEMA_READY_KEYS: set[tuple[str, int]] = set()

QUERY_HELP = (
    "Search shared Markdown memory and all permitted media streams (audio, screen, Feishu, email, "
    "docs, calendar, reminders, chat) by relevance. Supply up to 3 focused alternative_queries for "
    "vague wording. Read relevant hits with read_stream_event; notes and assistant messages are "
    "derived claims, not independent confirmation of their sources."
)
SEARCH_SCHEMA = {
    "name": "search_memory",
    "description": QUERY_HELP,
    "parameters": {
        "type": "object",
        "properties": {
            "query": {"type": "string", "minLength": 1, "maxLength": 300},
            "alternative_queries": {
                "type": "array",
                "maxItems": 3,
                "items": {"type": "string", "minLength": 1, "maxLength": 300},
            },
            "kind": {"type": "string", "enum": ["all", *dict.fromkeys(KINDS)]},
            "limit": {"type": "integer", "minimum": 1, "maximum": 50},
        },
        "required": ["query"],
        "additionalProperties": False,
    },
}
READ_SCHEMA = {
    "name": "read_memory_evidence",
    "description": (
        "Read the complete current source of a search hit in pages. Pass its id and revision; "
        "a changed or deleted source requires a fresh search. Follow next_offset until null."
    ),
    "parameters": {
        "type": "object",
        "properties": {
            "id": {"type": "string", "minLength": 1},
            "revision": {"type": "string", "minLength": 1},
            "offset": {"type": "integer", "minimum": 0},
            "limit": {"type": "integer", "minimum": 1, "maximum": 24000},
        },
        "required": ["id", "revision"],
        "additionalProperties": False,
    },
}


def execute_search_tool(data, name, arguments):
    schema = {"search_memory": SEARCH_SCHEMA, "read_memory_evidence": READ_SCHEMA}[name]["parameters"]
    if (
        not isinstance(arguments, dict)
        or set(arguments) - schema["properties"].keys()
        or set(schema["required"]) - arguments.keys()
    ):
        raise ValueError("Unexpected or missing search tool arguments")
    search = MemorySearch(data)
    return search.search(**arguments) if name == "search_memory" else search.read(**arguments)


def terms(text, *, indexing=False):
    """Unicode words plus CJK bigrams; index unigrams for single-character queries."""
    text = unicodedata.normalize("NFKC", text).casefold()
    result = []
    for part in re.split(r"([\u3400-\u9fff]+)", text):
        if part and "\u3400" <= part[0] <= "\u9fff":
            result.extend(part[i : i + 2] for i in range(len(part) - 1))
            if indexing or len(part) == 1:
                result.extend(part)
        else:
            result.extend(re.findall(r"[^\W_]+", part))
    return result


def _stamp(path: Path) -> str:
    stat = path.stat()
    wal = path.with_name(path.name + "-wal")
    wal_sig = ""
    if wal.is_file():
        try:
            wst = wal.stat()
            wal_sig = f"|{wst.st_size}:{wst.st_mtime_ns}"
        except OSError:
            pass
    return f"{stat.st_ino}:{stat.st_size}:{stat.st_mtime_ns}:{stat.st_ctime_ns}{wal_sig}"


def _document(
    identity: str,
    kind: str,
    text: str,
    metadata: dict,
    title: str = "",
    *,
    egress_policy: str = "cloud_ok",
    start_at: float | None = None,
    end_at: float | None = None,
    revision: str | None = None,
):
    rev = revision if revision is not None else digest(canonical([text, metadata]))
    return (identity, kind, text, canonical(metadata), title, rev, egress_policy, start_at, end_at)


class MemorySearch:
    def __init__(self, data):
        self.data = Path(data)
        self.path = self.data / "runtime" / "memory-search.sqlite"

    def _init_db_schema(self, db: sqlite3.Connection) -> None:
        uv = int(db.execute("PRAGMA user_version").fetchone()[0])
        if uv != _INDEX_SCHEMA_VERSION:
            db.executescript(
                """
                DROP TRIGGER IF EXISTS delete_passage;
                DROP TABLE IF EXISTS recall;
                DROP TABLE IF EXISTS passages;
                DROP TABLE IF EXISTS documents;
                DROP TABLE IF EXISTS groups;
                CREATE TABLE groups(id TEXT PRIMARY KEY, signature TEXT NOT NULL);
                CREATE TABLE documents(
                    id TEXT PRIMARY KEY,
                    group_id TEXT NOT NULL REFERENCES groups(id) ON DELETE CASCADE,
                    kind TEXT NOT NULL,
                    content TEXT NOT NULL,
                    metadata TEXT NOT NULL,
                    title TEXT NOT NULL,
                    revision TEXT NOT NULL,
                    egress_policy TEXT NOT NULL DEFAULT 'cloud_ok',
                    start_at REAL,
                    end_at REAL
                );
                CREATE INDEX idx_documents_kind_egress ON documents(kind, egress_policy);
                CREATE INDEX idx_documents_time ON documents(start_at, end_at);
                CREATE TABLE passages(
                    id INTEGER PRIMARY KEY,
                    document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                    start INTEGER NOT NULL,
                    end INTEGER NOT NULL
                );
                CREATE INDEX passages_document ON passages(document_id);
                CREATE VIRTUAL TABLE recall USING fts5(title, body, tokenize='porter unicode61');
                CREATE TRIGGER delete_passage AFTER DELETE ON passages BEGIN
                    DELETE FROM recall WHERE rowid=old.id;
                END;
                PRAGMA user_version=2;
                """
            )

    @contextmanager
    def _index(self):
        self.path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        with _file_lock(self.path.with_suffix(".lock")), closing(sqlite3.connect(self.path, timeout=10)) as db:
            try:
                self.path.chmod(0o600)
            except OSError:
                pass
            db.row_factory = sqlite3.Row
            db.execute("PRAGMA foreign_keys=ON")
            db.execute("PRAGMA journal_mode=WAL")
            db.execute("PRAGMA synchronous=NORMAL")
            schema_key = (str(self.path.resolve()), self.path.stat().st_ino)
            if schema_key not in _SCHEMA_READY_KEYS or db.execute("PRAGMA user_version").fetchone()[0] != _INDEX_SCHEMA_VERSION:
                self._init_db_schema(db)
                _SCHEMA_READY_KEYS.add(schema_key)
            with db:
                pending_stream_ack = self._refresh(db)
            if pending_stream_ack is not None:
                with StreamStore(self.data) as ss:
                    ss.set_cursor_exact("memory_search", pending_stream_ack)
            yield db

    @staticmethod
    def _upsert_document_in_tx(db: sqlite3.Connection, group: str, doc_tuple: tuple) -> None:
        identity, kind, text, metadata, title, revision, egress_policy, start_at, end_at = doc_tuple
        prev = db.execute(
            "SELECT kind, content, title, revision, egress_policy, start_at, end_at FROM documents WHERE id=?",
            (identity,),
        ).fetchone()
        if prev is not None and prev["kind"] == kind:
            content_same = prev["content"] == text and prev["title"] == title
            if content_same:
                if (
                    prev["revision"] != revision
                    or prev["egress_policy"] != egress_policy
                    or prev["start_at"] != start_at
                    or prev["end_at"] != end_at
                ):
                    db.execute(
                        "UPDATE documents SET metadata=?, revision=?, egress_policy=?, start_at=?, end_at=? WHERE id=?",
                        (metadata, revision, egress_policy, start_at, end_at, identity),
                    )
                return
            # Update document and diff passages in place so growing live streams (audio/screen)
            # keep stable `passages.rowid` without churning unchanged prefix chunks.
            db.execute(
                "UPDATE documents SET group_id=?, content=?, metadata=?, title=?, revision=?, "
                "egress_policy=?, start_at=?, end_at=? WHERE id=?",
                (group, text, metadata, title, revision, egress_policy, start_at, end_at, identity),
            )
            title_terms = " ".join(terms(title, indexing=True))
            existing_passages = db.execute(
                "SELECT id, start, end FROM passages WHERE document_id=? ORDER BY id ASC",
                (identity,),
            ).fetchall()
            desired_ranges: list[tuple[int, int]] = []
            if not text:
                desired_ranges.append((0, 0))
            else:
                for start in range(0, len(text), CHUNK_SIZE - CHUNK_OVERLAP):
                    end = min(len(text), start + CHUNK_SIZE)
                    desired_ranges.append((start, end))
                    if end == len(text):
                        break
            prev_content = prev["content"]
            prev_title = prev["title"]
            for idx, (start, end) in enumerate(desired_ranges):
                if idx < len(existing_passages):
                    p_row = existing_passages[idx]
                    p_id = int(p_row["id"])
                    if (
                        prev_title == title
                        and int(p_row["start"]) == start
                        and int(p_row["end"]) == end
                        and prev_content[start:end] == text[start:end]
                    ):
                        continue
                    db.execute("UPDATE passages SET start=?, end=? WHERE id=?", (start, end, p_id))
                    db.execute("DELETE FROM recall WHERE rowid=?", (p_id,))
                    db.execute(
                        "INSERT INTO recall(rowid,title,body) VALUES(?,?,?)",
                        (p_id, title_terms, " ".join(terms(text[start:end], indexing=True))),
                    )
                else:
                    cursor = db.execute(
                        "INSERT INTO passages(document_id,start,end) VALUES(?,?,?)", (identity, start, end)
                    )
                    db.execute(
                        "INSERT INTO recall(rowid,title,body) VALUES(?,?,?)",
                        (cursor.lastrowid, title_terms, " ".join(terms(text[start:end], indexing=True))),
                    )
            if len(existing_passages) > len(desired_ranges):
                for p_row in existing_passages[len(desired_ranges) :]:
                    db.execute("DELETE FROM passages WHERE id=?", (int(p_row["id"]),))
            return
        if prev is not None:
            db.execute("DELETE FROM documents WHERE id=?", (identity,))
        db.execute(
            "INSERT INTO documents VALUES(?,?,?,?,?,?,?,?,?,?)",
            (identity, group, kind, text, metadata, title, revision, egress_policy, start_at, end_at),
        )
        title_terms = " ".join(terms(title, indexing=True))
        if not text:
            cursor = db.execute(
                "INSERT INTO passages(document_id,start,end) VALUES(?,0,0)", (identity,)
            )
            db.execute("INSERT INTO recall(rowid,title,body) VALUES(?,?,?)", (cursor.lastrowid, title_terms, ""))
            return
        for start in range(0, len(text), CHUNK_SIZE - CHUNK_OVERLAP):
            end = min(len(text), start + CHUNK_SIZE)
            cursor = db.execute(
                "INSERT INTO passages(document_id,start,end) VALUES(?,?,?)", (identity, start, end)
            )
            db.execute(
                "INSERT INTO recall(rowid,title,body) VALUES(?,?,?)",
                (cursor.lastrowid, title_terms, " ".join(terms(text[start:end], indexing=True))),
            )
            if end == len(text):
                break

    def _refresh(self, db: sqlite3.Connection) -> int | None:
        known = dict(db.execute("SELECT id, signature FROM groups"))
        live_non_stream: set[str] = {"__stream_watermark__"}
        pending_stream_ack: int | None = None

        def sync_group(group: str, signature: str, load) -> None:
            live_non_stream.add(group)
            if known.get(group) == signature:
                return
            documents = load()
            if group in known:
                existing_ids = {
                    row["id"]
                    for row in db.execute("SELECT id FROM documents WHERE group_id=?", (group,))
                }
                db.execute("UPDATE groups SET signature=? WHERE id=?", (signature, group))
            else:
                existing_ids = set()
                db.execute("INSERT INTO groups VALUES(?,?)", (group, signature))
            seen_ids = set()
            for doc in documents:
                seen_ids.add(doc[0])
                self._upsert_document_in_tx(db, group, doc)
            stale = existing_ids - seen_ids
            if stale:
                db.executemany("DELETE FROM documents WHERE id=?", ((doc_id,) for doc_id in stale))

        # 1. Markdown memory vault (`memories/*.md`, `USER.md`, `MEMORY.md`).
        memory = MoMoMemory(self.data)
        root = memory.memories_dir.resolve()
        notes = []
        with _file_lock(memory.memories_dir / ".notebooks.lock"):
            files = [p for _, _, p in memory._notebook_files()]
            files += [memory.memories_dir / name for name in ("USER.md", "MEMORY.md")]
            for path in files:
                if not path.is_file() or not path.resolve().is_relative_to(root):
                    continue
                relative = path.relative_to(memory.memories_dir).as_posix()
                identity = "note:" + relative
                try:
                    signature = _stamp(path)
                    if known.get(identity) == signature:
                        live_non_stream.add(identity)
                        continue
                    text = path.read_text(encoding="utf-8")
                except FileNotFoundError:
                    continue
                doc = _document(
                    identity,
                    "note",
                    text,
                    {"path": relative, "basis": "derived"},
                    relative + " " + next(iter(text.splitlines()), ""),
                )
                notes.append((identity, signature, doc))
        for identity, signature, doc in notes:
            sync_group(identity, signature, lambda doc=doc: [doc])

        # 2. O(delta) unified StreamStore sync covering ALL streams (screen, im, email, doc, calendar, reminder, audio, chat).
        context_path = self.data / "context" / "context.sqlite"
        streams_path = self.data / "context" / "streams.sqlite"
        chat_path = self.data / "runtime" / "conversation.sqlite"
        has_any_stream_source = streams_path.is_file() or context_path.is_file() or chat_path.is_file()
        if has_any_stream_source:
            with StreamStore(self.data) as ss:
                if ss.get_meta("migration_status") is None and (context_path.is_file() or chat_path.is_file()):
                    migrate_legacy_stores_to_streams(self.data, stream_store=ss)

                # Reconcile conversation.sqlite edits/deletes into StreamStore only when its file/WAL stat changed.
                if chat_path.is_file():
                    chat_stamp = _stamp(chat_path)
                    if ss.get_meta("chat_reconcile_stamp") != chat_stamp:
                        reconcile_chat_messages(ss, chat_path)
                        ss.set_meta("chat_reconcile_stamp", chat_stamp)

                # Track synced stream sequence atomically inside memory-search.sqlite so FTS5 and
                # its cursor commit together (never advancing streams.sqlite before db commits).
                try:
                    local_seq = int(known.get("__stream_watermark__", "0"))
                except ValueError:
                    local_seq = 0
                cur_seq, _ = ss.get_cursor("memory_search")
                cursor_seq = min(local_seq, cur_seq) if "__stream_watermark__" in known else 0
                if cursor_seq > ss.max_ingest_seq():
                    cursor_seq = 0

                while True:
                    batch = ss.pull_since(
                        "memory_search",
                        routing_flag="search",
                        egress_allowed=ALL_EGRESS_POLICIES,
                        include_tombstones=True,
                        after_seq=cursor_seq,
                        limit=200,
                    )
                    events = batch["events"]
                    for ev in events:
                        group_id = f"stream:{ev.id}"
                        if ev.deleted or ev.excluded:
                            db.execute("DELETE FROM groups WHERE id=?", (group_id,))
                            continue
                        db.execute(
                            "INSERT INTO groups VALUES(?,?) ON CONFLICT(id) DO UPDATE SET signature=excluded.signature",
                            (group_id, str(ev.ingest_seq)),
                        )
                        meta = {
                            "modality": ev.modality,
                            "channel": ev.channel,
                            "start_at": ev.start_at,
                            "end_at": ev.end_at,
                            "origin_ref": ev.origin_ref,
                            "trust_level": ev.trust_level,
                            "egress_policy": ev.egress_policy,
                            "title": ev.title,
                            "actors": list(ev.actors),
                            "tags": list(ev.tags),
                            **{
                                k: v
                                for k, v in (ev.facets or {}).items()
                                if k in (
                                    "connector", "item_type", "item_id", "thread_id", "sender",
                                    "channel_name", "app_name", "app_bundle", "window_title",
                                    "domain", "url", "seq", "role", "basis", "source_id", "source_revision",
                                )
                            },
                        }
                        # Keep chat basis compatible with existing chat attribution assertions.
                        if ev.modality == "chat":
                            meta.setdefault("created_at", ev.start_at)
                        elif ev.modality in ("im", "email", "doc"):
                            meta.setdefault("occurred_at", ev.start_at)
                            meta.setdefault("basis", "external_connector")
                        elif ev.modality == "screen":
                            meta.setdefault("basis", "screen_observation")
                        elif ev.modality == "audio":
                            meta.setdefault("basis", "audio_stream")

                        if ev.modality == "chat":
                            title_str = str((ev.facets or {}).get("role") or "")
                        else:
                            title_str = " ".join(
                                p
                                for p in (
                                    ev.title,
                                    " ".join(str(a.get("name") or "") for a in ev.actors),
                                    str((ev.facets or {}).get("app_name") or ""),
                                    str((ev.facets or {}).get("domain") or ""),
                                    str((ev.facets or {}).get("channel_name") or ""),
                                )
                                if p
                            )
                        doc = _document(
                            ev.id,
                            ev.modality,
                            ev.text,
                            meta,
                            title_str,
                            egress_policy=ev.egress_policy,
                            start_at=ev.start_at,
                            end_at=ev.end_at,
                            revision=str(ev.revision),
                        )
                        self._upsert_document_in_tx(db, group_id, doc)
                    next_seq = int(batch["next_ingest_seq"])
                    if next_seq > cursor_seq:
                        cursor_seq = next_seq
                    if not batch["has_more"] or not events:
                        break

                if cursor_seq != local_seq or "__stream_watermark__" not in known or cursor_seq != cur_seq:
                    db.execute(
                        "INSERT INTO groups VALUES('__stream_watermark__', ?) "
                        "ON CONFLICT(id) DO UPDATE SET signature=excluded.signature",
                        (str(cursor_seq),),
                    )
                    pending_stream_ack = cursor_seq

        # 3. Per-span audio jump index (`kind='recording'`) exclusively for `/v1/recordings/search`
        #    character-offset transcript navigation in client detail views.
        if context_path.is_file():
            store = ContextStore(context_path.parent)
            updates = []
            try:
                store.db.execute("BEGIN")
                overrides = defaultdict(list)
                for row in store.db.execute(
                    "SELECT source_id,span_id,speaker,is_owner FROM span_speaker_overrides ORDER BY span_id"
                ):
                    overrides[row["source_id"]].append(tuple(row))
                exclusions = defaultdict(list)
                for row in store.db.execute(
                    "SELECT source_id,speaker,span_ids,recorded_from FROM speaker_exclusions ORDER BY id"
                ):
                    exclusions[row["source_id"]].append(tuple(row))
                rows = store.db.execute("SELECT id,revision,updated FROM sources WHERE deleted=0").fetchall()
                for row in rows:
                    source_id = row["id"]
                    signature = digest(
                        canonical([
                            "source-offset-v1",
                            row["revision"],
                            row["updated"],
                            overrides[source_id],
                            exclusions[source_id],
                            exclusions[None],
                        ])
                    )
                    group = "recording:" + source_id
                    live_non_stream.add(group)
                    if known.get(group) != signature:
                        payload = json.loads(
                            store.db.execute("SELECT payload FROM sources WHERE id=?", (row["id"],)).fetchone()[0]
                        )
                        spans = store._apply_speaker_overrides(row["id"], payload["spans"])
                        documents = []
                        source_offset = 0
                        for seq, span in enumerate(spans):
                            speaker, owner, _ = classify_transcript_span(span)
                            documents.append(
                                _document(
                                    f"recording:{row['id']}:{span['id']}",
                                    "recording",
                                    span["text"],
                                    {
                                        "source_id": row["id"],
                                        "source_revision": row["revision"],
                                        "span_id": span["id"],
                                        "recorded_at": span["recorded_at"],
                                        "source_offset": source_offset,
                                        "source_end": source_offset + len(span["text"]),
                                        "speaker": speaker,
                                        "is_owner": owner,
                                        "seq": seq,
                                        "speaker_attribution_excluded": span.get("speaker_attribution_excluded") is True,
                                        "title": payload.get("title") or row["id"],
                                        "basis": "transcript",
                                    },
                                    speaker or "",
                                    egress_policy="cloud_ok",
                                    start_at=float(span["recorded_at"]),
                                    end_at=float(span.get("end_at") or span["recorded_at"]),
                                )
                            )
                            source_offset += len(span["text"]) + 1
                        updates.append((group, signature, documents))
            finally:
                store.close()
            for group, signature, documents in updates:
                sync_group(group, signature, lambda documents=documents: documents)

        # Prune deleted notes or recording groups (never touch `stream:*`, which is tombstone-managed).
        stale_non_stream = [
            key
            for key in known
            if not key.startswith("stream:") and key not in live_non_stream
        ]
        if stale_non_stream:
            db.executemany("DELETE FROM groups WHERE id=?", ((key,) for key in stale_non_stream))
        return pending_stream_ack

    def _validate_queries(self, query: str, alternative_queries: list[str] | None, limit: int) -> list[str]:
        if not isinstance(query, str) or not query.strip() or len(query) > 300:
            raise ValueError("query must contain 1...300 characters")
        alternatives = [] if alternative_queries is None else alternative_queries
        if not isinstance(alternatives, list) or len(alternatives) > 3 or any(
            not isinstance(q, str) or not q.strip() or len(q) > 300 for q in alternatives
        ):
            raise ValueError("alternative_queries must contain at most 3 queries of 1...300 characters")
        if type(limit) is not int or not 1 <= limit <= 50:
            raise ValueError("Invalid limit (1...50)")
        return list(dict.fromkeys(q.strip() for q in [query, *alternatives]))

    def _validate_search(self, query, alternative_queries, kind, limit):
        queries = self._validate_queries(query, alternative_queries, limit)
        if kind not in ("all", *KINDS):
            raise ValueError("Invalid kind or limit (1...50)")
        return queries

    @staticmethod
    def _expand_kind_filter(kind: str) -> tuple[str, ...] | None:
        if kind == "all":
            # Exclude duplicate `audio` segment docs from legacy `search(kind="all")` when per-span
            # `recording` docs are present, while surfacing note, recording, screen, im, email, doc, calendar, reminder, chat.
            return ("note", "recording", "screen", "im", "email", "doc", "calendar", "reminder", "chat")
        if kind == "connector":
            return ("im", "email", "doc")
        return (kind,)

    def _query_db(
        self,
        db: sqlite3.Connection,
        queries: list[str],
        *,
        allowed_kinds: Sequence[str] | None,
        egress_allowed: Sequence[EgressPolicy],
        start_at: float | None = None,
        end_at: float | None = None,
        limit: int = 10,
        read_tool: str = "read_memory_evidence",
    ) -> dict:
        hits, scores, per_query = {}, defaultdict(float), []
        candidate_overflow = False

        extra_clauses = [f"d.egress_policy IN ({','.join('?' for _ in egress_allowed)})"]
        extra_params: list = list(egress_allowed)
        if allowed_kinds is not None:
            kinds_tuple = tuple(dict.fromkeys(allowed_kinds))
            extra_clauses.append(f"d.kind IN ({','.join('?' for _ in kinds_tuple)})")
            extra_params.extend(kinds_tuple)
        if start_at is not None:
            extra_clauses.append("(d.end_at IS NULL OR d.end_at >= ?)")
            extra_params.append(float(start_at))
        if end_at is not None:
            extra_clauses.append("(d.start_at IS NULL OR d.start_at <= ?)")
            extra_params.append(float(end_at))
        where_extra = " AND ".join(extra_clauses)

        for q in queries:
            words = list(dict.fromkeys(terms(q)))
            expression = " OR ".join('"' + word.replace('"', '""') + '"' for word in words)
            if not expression:
                per_query.append([])
                continue
            rows = db.execute(
                f"""WITH ranked AS MATERIALIZED (
                    SELECT p.document_id, p.start, p.end, bm25(recall, 2.0, 1.0) AS rank
                    FROM recall JOIN passages p ON p.id=recall.rowid JOIN documents d ON d.id=p.document_id
                    WHERE recall MATCH ? AND {where_extra}
                ), best AS (
                    SELECT *, row_number() OVER (PARTITION BY document_id ORDER BY rank,start) AS position FROM ranked
                )
                SELECT d.id,d.kind,d.metadata,d.revision,b.start,b.end,b.rank,
                       substr(d.content,b.start+1,b.end-b.start) AS snippet, length(d.content) AS total
                FROM best b JOIN documents d ON d.id=b.document_id
                WHERE b.position=1 ORDER BY b.rank,d.id LIMIT 51""",
                (expression, *extra_params),
            ).fetchall()
            candidate_overflow |= len(rows) > 50
            unique = {row["id"]: row for row in rows[:50]}
            ranked = list(unique)
            per_query.append(ranked)
            for rank, identity in enumerate(ranked, 1):
                scores[identity] += 1 / (40 + rank)
                if identity not in hits or unique[identity]["rank"] < hits[identity]["rank"]:
                    hits[identity] = unique[identity]

        order = list(dict.fromkeys([r[0] for r in per_query if r] + sorted(scores, key=lambda k: (-scores[k], k))))
        matches = []
        for identity in order[:limit]:
            row = hits[identity]
            match = self._result(row, row["snippet"], row["start"], row["total"], read_tool=read_tool)
            match["score"] = round(scores[identity], 6)
            match["matched_queries"] = [q for q, ids in zip(queries, per_query) if identity in ids]
            if row["kind"] == "note" and match.get("path"):
                try:
                    from memory_graph import related_nodes_for_path
                    related = related_nodes_for_path(self.data, str(match["path"]), limit=3, window="30d")
                    if related:
                        match["related_nodes"] = related
                except Exception:
                    pass
            matches.append(match)
        return {
            "method": "bm25_multi_query_rrf",
            "queries": queries,
            "matches": matches,
            "has_more": candidate_overflow or len(order) > limit,
        }

    def search_streams(
        self,
        query: str,
        *,
        alternative_queries: list[str] | None = None,
        modalities: Sequence[str] | None = None,
        start_at: float | None = None,
        end_at: float | None = None,
        egress_allowed: Sequence[EgressPolicy] = CLOUD_EGRESS_ALLOWED,
        limit: int = 12,
    ) -> dict:
        """Unified multi-modality search over Markdown notes and StreamStore events."""
        queries = self._validate_queries(query, alternative_queries, limit)
        egress = _validate_egress_allowed(egress_allowed)
        valid_searchable = ("note", *VALID_MODALITIES)
        if modalities:
            allowed = tuple(dict.fromkeys(str(m) for m in modalities))
            invalid = [m for m in allowed if m not in valid_searchable]
            if invalid:
                raise ValueError(f"Invalid modalities: {invalid}")
        else:
            allowed = ("note", "audio", "screen", "im", "email", "doc", "calendar", "reminder", "chat")
        with self._index() as db:
            return self._query_db(
                db,
                queries,
                allowed_kinds=allowed,
                egress_allowed=egress,
                start_at=start_at,
                end_at=end_at,
                limit=limit,
                read_tool="read_stream_event",
            )

    def search(
        self,
        query,
        alternative_queries=None,
        kind="all",
        limit=10,
        *,
        egress_allowed: Sequence[EgressPolicy] = CLOUD_EGRESS_ALLOWED,
    ):
        queries = self._validate_search(query, alternative_queries, kind, limit)
        allowed_kinds = self._expand_kind_filter(kind)
        with self._index() as db:
            return self._query_db(
                db,
                queries,
                allowed_kinds=allowed_kinds,
                egress_allowed=egress_allowed,
                limit=limit,
                read_tool="read_memory_evidence",
            )

    def search_batch(self, specs, *, egress_allowed: Sequence[EgressPolicy] = CLOUD_EGRESS_ALLOWED):
        """Run multiple search specs inside one lock & incremental index refresh."""
        validated = [
            (
                self._validate_search(s["query"], s.get("alternative_queries"), s.get("kind", "all"), s.get("limit", 10)),
                self._expand_kind_filter(s.get("kind", "all")),
                s.get("limit", 10),
            )
            for s in specs
        ]
        with self._index() as db:
            return [
                self._query_db(db, queries, allowed_kinds=allowed, egress_allowed=egress_allowed, limit=limit)
                for queries, allowed, limit in validated
            ]

    @staticmethod
    def _result(row, text, offset, total, *, read_tool: str = "read_memory_evidence"):
        end = offset + len(text)
        kind_out = row["kind"]
        if read_tool == "read_memory_evidence" and kind_out in ("im", "email", "doc"):
            kind_out = "connector"
        return {
            "id": row["id"],
            "kind": kind_out,
            "modality": row["kind"],
            "revision": row["revision"],
            **json.loads(row["metadata"]),
            "text": text,
            "offset": offset,
            "total_characters": total,
            "next_offset": end if end < total else None,
            "truncated": offset > 0 or end < total,
            "read": {"tool": read_tool, "arguments": {"id": row["id"], "revision": row["revision"]}},
        }

    def read(
        self,
        id,
        revision,
        offset=0,
        limit=12000,
        *,
        egress_allowed: Sequence[EgressPolicy] = CLOUD_EGRESS_ALLOWED,
    ):
        if not isinstance(id, str) or not isinstance(revision, str) or not revision:
            raise ValueError("id and revision are required")
        if type(offset) is not int or offset < 0 or type(limit) is not int or not 1 <= limit <= 24000:
            raise ValueError("Invalid offset or limit (1...24000)")
        with self._index() as db:
            row = db.execute("SELECT * FROM documents WHERE id=?", (id,)).fetchone()
            if row is None or row["revision"] != revision:
                raise Conflict("Evidence changed or was deleted; search again for the current source")
            if row["egress_policy"] not in egress_allowed:
                raise PermissionError(f"Evidence {id} egress_policy={row['egress_policy']} is not permitted")
            if offset > len(row["content"]):
                raise ValueError("offset exceeds source length")
            return self._result(row, row["content"][offset : offset + limit], offset, len(row["content"]))

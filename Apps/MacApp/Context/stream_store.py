"""Unified Media Stream store (`context/streams.sqlite`): single source of truth for all modalities."""
from __future__ import annotations

import base64
from contextlib import contextmanager
from dataclasses import dataclass, field
import hashlib
import json
import math
import os
from pathlib import Path
import sqlite3
import threading
import time
from typing import Any, Literal, Sequence

Modality = Literal[
    "audio", "screen", "im", "email", "doc",
    "location", "calendar", "reminder", "motion", "health", "chat",
]
TrustLevel = Literal["user_explicit", "self_authored", "observed_ambient"]
EgressPolicy = Literal["local_only", "redacted_cloud_ok", "cloud_ok"]
RoutingFlag = Literal["search", "situational", "dream", "pulse", "realtime"]
ChangeKind = Literal["created", "content_updated", "metadata_updated", "tombstoned"]

VALID_MODALITIES: frozenset[str] = frozenset({
    "audio", "screen", "im", "email", "doc",
    "location", "calendar", "reminder", "motion", "health", "chat",
})
TRUST_RANK: dict[str, int] = {"observed_ambient": 1, "self_authored": 2, "user_explicit": 3}
VALID_TRUST_LEVELS: frozenset[str] = frozenset(TRUST_RANK)
CLOUD_EGRESS_ALLOWED: tuple[EgressPolicy, ...] = ("redacted_cloud_ok", "cloud_ok")
ALL_EGRESS_POLICIES: tuple[EgressPolicy, ...] = ("local_only", "redacted_cloud_ok", "cloud_ok")
VALID_EGRESS_POLICIES: frozenset[str] = frozenset(ALL_EGRESS_POLICIES)
VALID_ROUTING_FLAGS: frozenset[str] = frozenset({"search", "situational", "dream", "pulse", "realtime"})
VALID_CHANGE_KINDS: frozenset[str] = frozenset({"created", "content_updated", "metadata_updated", "tombstoned"})

SCHEMA_VERSION = "1"
_SCHEMA_LOCK = threading.Lock()
_SCHEMA_READY_KEYS: set[tuple[str, int, int]] = set()


def canonical_json(value: Any) -> str:
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def sha256_hex(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def _db_identity(db_path: Path) -> tuple[str, int, int] | None:
    try:
        st = os.stat(db_path)
        return (str(db_path.resolve()), st.st_dev, st.st_ino) if st.st_size > 0 else None
    except OSError:
        return None


def resolve_streams_db_path(data_or_context_dir: str | Path) -> Path:
    root = Path(data_or_context_dir)
    if root.name == "context" or (root / "context.sqlite").is_file() or (root / "streams.sqlite").is_file():
        return root / "streams.sqlite"
    return root / "context" / "streams.sqlite"


def resolve_data_dir(data_or_context_dir: str | Path) -> Path:
    root = Path(data_or_context_dir)
    return root.parent if root.name == "context" else root


def _finite_ts(value: Any, label: str) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(float(value)):
        raise ValueError(f"{label} must be a finite number")
    return float(value)


def _check_enum_seq(values: Sequence[str], valid: frozenset[str], label: str) -> tuple[str, ...]:
    out = tuple(dict.fromkeys(str(v) for v in values))
    invalid = [v for v in out if v not in valid]
    if invalid:
        raise ValueError(f"Invalid {label}: {invalid}")
    return out


def _validate_egress_allowed(egress_allowed: Sequence[str]) -> tuple[str, ...]:
    if not isinstance(egress_allowed, (tuple, list, set, frozenset)) or not egress_allowed:
        raise ValueError("egress_allowed must be a non-empty sequence of egress policies")
    return _check_enum_seq(list(egress_allowed), VALID_EGRESS_POLICIES, "egress_allowed")


def _escape_like_prefix(prefix: str) -> str:
    return prefix.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_") + "%"


def _encode_window_cursor(start_at: float, event_id: str) -> str:
    payload = canonical_json({"s": repr(float(start_at)), "id": str(event_id)}).encode("utf-8")
    return base64.urlsafe_b64encode(payload).decode("ascii")


def _decode_window_cursor(cursor: str) -> tuple[float, str]:
    try:
        obj = json.loads(base64.urlsafe_b64decode(cursor.encode("ascii")).decode("utf-8"))
        start_val, event_id = float(obj["s"]), str(obj["id"])
        if not math.isfinite(start_val) or not event_id:
            raise ValueError("Invalid cursor values")
        return start_val, event_id
    except Exception as exc:
        raise ValueError("Invalid stream window cursor") from exc


def _load_json(raw: Any, expected_type: type, default: Any) -> Any:
    try:
        obj = json.loads(raw)
        if isinstance(obj, expected_type):
            return obj
    except Exception:
        pass
    return default


@dataclass(frozen=True)
class StreamEventWrite:
    id: str
    modality: Modality
    channel: str
    start_at: float
    end_at: float
    text: str
    trust_level: TrustLevel
    egress_policy: EgressPolicy
    routing_flags: frozenset[RoutingFlag] | tuple[RoutingFlag, ...]
    title: str = ""
    device_id: str = ""
    timezone_offset: int | None = None
    boundary_complete: bool = True
    actors: tuple[dict[str, Any], ...] = ()
    tags: tuple[str, ...] = ()
    facets: dict[str, Any] = field(default_factory=dict)
    origin_ref: str = ""
    canonical_content_key: str | None = None
    excluded: bool = False
    excluded_reason: str = ""

    def validate(self) -> tuple[float, float, int | None, str, str, str, str, str, str]:
        if not isinstance(self.id, str) or not 1 <= len(self.id) <= 512:
            raise ValueError("StreamEventWrite.id must be 1..512 chars")
        if self.modality not in VALID_MODALITIES:
            raise ValueError(f"Invalid modality: {self.modality}")
        if not isinstance(self.channel, str) or not 1 <= len(self.channel) <= 128:
            raise ValueError("StreamEventWrite.channel must be 1..128 chars")
        start_at = _finite_ts(self.start_at, "start_at")
        end_at = _finite_ts(self.end_at, "end_at")
        if end_at < start_at:
            raise ValueError("end_at cannot precede start_at")
        tz_off = self.timezone_offset
        if tz_off is not None and (type(tz_off) is not int or not -64800 <= tz_off <= 64800):
            raise ValueError("timezone_offset must be an integer within [-64800, 64800]")
        if self.trust_level not in VALID_TRUST_LEVELS:
            raise ValueError(f"Invalid trust_level: {self.trust_level}")
        if self.egress_policy not in VALID_EGRESS_POLICIES:
            raise ValueError(f"Invalid egress_policy: {self.egress_policy}")
        flags = sorted(_check_enum_seq([str(f).strip() for f in self.routing_flags if str(f).strip()], VALID_ROUTING_FLAGS, "routing_flags"))
        if self.modality == "screen" and "realtime" in flags:
            raise ValueError("Screen modality events must never declare 'realtime' routing")
        routing_str = ",".join(flags)
        actors_json = canonical_json(list(self.actors))
        tags_json = canonical_json(list(self.tags))
        facets_json = canonical_json(self.facets if isinstance(self.facets, dict) else {})
        content_basis = self.canonical_content_key if self.canonical_content_key is not None else str(self.text or "")
        content_hash = sha256_hex(canonical_json([
            self.modality, self.channel, round(start_at, 3), round(end_at, 3), str(self.title or ""), content_basis,
        ]))
        metadata_hash = sha256_hex(canonical_json([
            self.device_id, tz_off, bool(self.boundary_complete), actors_json, tags_json,
            facets_json, self.origin_ref, self.trust_level, self.egress_policy, routing_str,
        ]))
        return start_at, end_at, tz_off, routing_str, actors_json, tags_json, facets_json, content_hash, metadata_hash


@dataclass(frozen=True)
class StreamEvent:
    id: str
    modality: str
    channel: str
    device_id: str
    revision: int
    ingest_seq: int
    change_kind: str
    start_at: float
    end_at: float
    timezone_offset: int | None
    boundary_complete: bool
    title: str
    text: str
    actors: tuple[dict[str, Any], ...]
    tags: tuple[str, ...]
    facets: dict[str, Any]
    origin_ref: str
    trust_level: str
    egress_policy: str
    routing_flags: frozenset[str]
    excluded: bool
    excluded_reason: str
    deleted: bool
    created_at: float
    updated_at: float

    def to_dict(self, *, include_text: bool = True, preview_chars: int | None = None) -> dict[str, Any]:
        out: dict[str, Any] = {
            "id": self.id, "modality": self.modality, "channel": self.channel,
            "device_id": self.device_id, "revision": self.revision, "ingest_seq": self.ingest_seq,
            "change_kind": self.change_kind, "start_at": self.start_at, "end_at": self.end_at,
            "timezone_offset": self.timezone_offset, "boundary_complete": self.boundary_complete,
            "title": self.title, "actors": list(self.actors), "tags": list(self.tags),
            "facets": dict(self.facets), "origin_ref": self.origin_ref, "trust_level": self.trust_level,
            "egress_policy": self.egress_policy, "routing_flags": sorted(self.routing_flags),
            "excluded": self.excluded, "deleted": self.deleted,
            "total_characters": len(self.text), "created_at": self.created_at, "updated_at": self.updated_at,
        }
        if include_text:
            truncated = preview_chars is not None and len(self.text) > preview_chars
            out["text"] = self.text[:preview_chars] if truncated else self.text
            out["truncated"] = truncated
        return out


def _row_to_event(row: sqlite3.Row) -> StreamEvent:
    raw_flags = str(row["routing_flags"] or "")
    return StreamEvent(
        id=str(row["id"]), modality=str(row["modality"]), channel=str(row["channel"]),
        device_id=str(row["device_id"] or ""), revision=int(row["revision"]), ingest_seq=int(row["ingest_seq"]),
        change_kind=str(row["change_kind"]), start_at=float(row["start_at"]), end_at=float(row["end_at"]),
        timezone_offset=int(row["timezone_offset"]) if row["timezone_offset"] is not None else None,
        boundary_complete=bool(row["boundary_complete"]), title=str(row["title"] or ""), text=str(row["text"] or ""),
        actors=tuple(_load_json(row["actors_json"], list, [])),
        tags=tuple(_load_json(row["tags_json"], list, [])),
        facets=_load_json(row["facets_json"], dict, {}),
        origin_ref=str(row["origin_ref"] or ""), trust_level=str(row["trust_level"]),
        egress_policy=str(row["egress_policy"]),
        routing_flags=frozenset(p for p in raw_flags.split(",") if p),
        excluded=bool(row["excluded"]), excluded_reason=str(row["excluded_reason"] or ""),
        deleted=bool(row["deleted"]), created_at=float(row["created_at"]), updated_at=float(row["updated_at"]),
    )


class StreamStore:
    """Thread-safe WAL SQLite store for unified multi-modality StreamEvents."""

    def __init__(self, data_or_context_dir: str | Path) -> None:
        self.data_dir = resolve_data_dir(data_or_context_dir)
        self.db_path = resolve_streams_db_path(data_or_context_dir)
        self.db_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        existing_id = _db_identity(self.db_path)
        self.db = sqlite3.connect(self.db_path, timeout=10, isolation_level=None)
        try:
            self.db.row_factory = sqlite3.Row
            self.db.execute("PRAGMA foreign_keys=ON")
            self.db.execute("PRAGMA busy_timeout=10000")
            self.db.execute("PRAGMA synchronous=NORMAL")
            with _SCHEMA_LOCK:
                needs_init = existing_id is None or existing_id not in _SCHEMA_READY_KEYS
            if needs_init:
                self._init_schema()
        except BaseException:
            self.db.close()
            raise

    def _init_schema(self) -> None:
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.executescript("""
            CREATE TABLE IF NOT EXISTS stream_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            INSERT OR IGNORE INTO stream_meta VALUES ('schema_version', '1');
            INSERT OR IGNORE INTO stream_meta VALUES ('next_ingest_seq', '0');

            CREATE TABLE IF NOT EXISTS stream_events (
                id TEXT PRIMARY KEY,
                modality TEXT NOT NULL CHECK (modality IN (
                    'audio','screen','im','email','doc','location','calendar','reminder','motion','health','chat'
                )),
                channel TEXT NOT NULL,
                device_id TEXT NOT NULL DEFAULT '',
                revision INTEGER NOT NULL DEFAULT 1 CHECK (revision >= 1),
                ingest_seq INTEGER NOT NULL UNIQUE CHECK (ingest_seq >= 1),
                change_kind TEXT NOT NULL CHECK (change_kind IN ('created','content_updated','metadata_updated','tombstoned')),
                start_at REAL NOT NULL,
                end_at REAL NOT NULL CHECK (end_at >= start_at),
                timezone_offset INTEGER CHECK (timezone_offset IS NULL OR (timezone_offset >= -64800 AND timezone_offset <= 64800)),
                boundary_complete INTEGER NOT NULL DEFAULT 1 CHECK (boundary_complete IN (0, 1)),
                title TEXT NOT NULL DEFAULT '',
                text TEXT NOT NULL DEFAULT '',
                actors_json TEXT NOT NULL DEFAULT '[]',
                tags_json TEXT NOT NULL DEFAULT '[]',
                facets_json TEXT NOT NULL DEFAULT '{}',
                origin_ref TEXT NOT NULL DEFAULT '',
                trust_level TEXT NOT NULL CHECK (trust_level IN ('user_explicit','self_authored','observed_ambient')),
                egress_policy TEXT NOT NULL CHECK (egress_policy IN ('local_only','redacted_cloud_ok','cloud_ok')),
                routing_flags TEXT NOT NULL DEFAULT '',
                content_hash TEXT NOT NULL,
                metadata_hash TEXT NOT NULL,
                excluded INTEGER NOT NULL DEFAULT 0 CHECK (excluded IN (0, 1)),
                excluded_reason TEXT NOT NULL DEFAULT '',
                deleted INTEGER NOT NULL DEFAULT 0 CHECK (deleted IN (0, 1)),
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_se_active_time ON stream_events(deleted, excluded, end_at, start_at);
            CREATE INDEX IF NOT EXISTS idx_se_modality_time ON stream_events(modality, deleted, excluded, start_at DESC, id ASC);
            CREATE INDEX IF NOT EXISTS idx_se_ingest_seq ON stream_events(ingest_seq ASC);
            CREATE INDEX IF NOT EXISTS idx_se_origin_ref ON stream_events(origin_ref) WHERE origin_ref != '';

            CREATE TABLE IF NOT EXISTS stream_cursors (
                consumer TEXT PRIMARY KEY,
                last_ingest_seq INTEGER NOT NULL DEFAULT 0 CHECK (last_ingest_seq >= 0),
                state_json TEXT NOT NULL DEFAULT '{}',
                updated_at REAL NOT NULL
            );
        """)
        try:
            self.db_path.chmod(0o600)
        except OSError:
            pass
        ident = _db_identity(self.db_path)
        if ident is not None:
            with _SCHEMA_LOCK:
                _SCHEMA_READY_KEYS.add(ident)

    def close(self) -> None:
        self.db.close()

    def __enter__(self) -> StreamStore:
        return self

    def __exit__(self, *_exc: object) -> None:
        self.close()

    @contextmanager
    def write(self):
        if self.db.in_transaction:
            yield
            return
        self.db.execute("BEGIN IMMEDIATE")
        try:
            yield
        except BaseException:
            if self.db.in_transaction:
                self.db.execute("ROLLBACK")
            raise
        else:
            if self.db.in_transaction:
                self.db.execute("COMMIT")

    def _set_meta_in_tx(self, key: str, value: str) -> None:
        self.db.execute(
            "INSERT INTO stream_meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
            (str(key), str(value)),
        )

    def _next_seq_in_tx(self) -> int:
        nxt = self.max_ingest_seq() + 1
        self._set_meta_in_tx("next_ingest_seq", str(nxt))
        return nxt

    def max_ingest_seq(self) -> int:
        row = self.db.execute("SELECT value FROM stream_meta WHERE key='next_ingest_seq'").fetchone()
        return int(row["value"]) if row else 0

    def get_meta(self, key: str, default: str | None = None) -> str | None:
        row = self.db.execute("SELECT value FROM stream_meta WHERE key=?", (key,)).fetchone()
        return str(row["value"]) if row else default

    def set_meta(self, key: str, value: str) -> None:
        with self.write():
            self._set_meta_in_tx(key, value)

    def load_meta_dict(self, key: str) -> dict[str, dict[str, Any]]:
        obj = _load_json(self.get_meta(key) or "", dict, {})
        return {str(k): v for k, v in obj.items() if isinstance(v, dict)}

    def update_meta_dict(self, key: str, entry_key: str, entry_value: dict[str, Any]) -> None:
        with self.write():
            meta_map = self.load_meta_dict(key)
            meta_map[str(entry_key)] = dict(entry_value)
            self._set_meta_in_tx(key, canonical_json(meta_map))

    def _tombstone_id_in_tx(self, event_id: str, now: float, *, exclude_reason: str | None = None) -> int | None:
        if exclude_reason is not None:
            row = self.db.execute("SELECT excluded FROM stream_events WHERE id=?", (event_id,)).fetchone()
            if row is None or int(row["excluded"]) == 1:
                return None
            seq = self._next_seq_in_tx()
            self.db.execute(
                "UPDATE stream_events SET excluded=1, excluded_reason=?, revision=revision+1, "
                "ingest_seq=?, change_kind='tombstoned', updated_at=? WHERE id=?",
                (exclude_reason, seq, now, event_id),
            )
            return seq
        row = self.db.execute("SELECT deleted FROM stream_events WHERE id=?", (event_id,)).fetchone()
        if row is None or int(row["deleted"]) == 1:
            return None
        seq = self._next_seq_in_tx()
        self.db.execute(
            "UPDATE stream_events SET deleted=1, revision=revision+1, ingest_seq=?, "
            "change_kind='tombstoned', updated_at=? WHERE id=?",
            (seq, now, event_id),
        )
        return seq

    def _upsert_one_in_tx(self, ev: StreamEventWrite, now: float) -> tuple[str, int, ChangeKind] | None:
        start_at, end_at, tz_off, routing_str, actors_json, tags_json, facets_json, content_hash, metadata_hash = ev.validate()
        prev = self.db.execute(
            "SELECT revision, content_hash, metadata_hash, excluded, deleted FROM stream_events WHERE id=?",
            (ev.id,),
        ).fetchone()
        if prev is not None and int(prev["excluded"]) == 1:
            return None  # Permanent user-forget tombstone cannot be resurrected by re-sync.

        eff_excl = 1 if ev.excluded else 0
        common = (
            ev.modality, ev.channel, ev.device_id, start_at, end_at, tz_off, int(bool(ev.boundary_complete)),
            str(ev.title or ""), str(ev.text or ""), actors_json, tags_json, facets_json, str(ev.origin_ref or ""),
            ev.trust_level, ev.egress_policy, routing_str, content_hash, metadata_hash, eff_excl, ev.excluded_reason,
        )
        if prev is None:
            seq = self._next_seq_in_tx()
            ck: ChangeKind = "tombstoned" if eff_excl else "created"
            self.db.execute(
                "INSERT INTO stream_events (id,revision,ingest_seq,change_kind,deleted,created_at,updated_at,"
                "modality,channel,device_id,start_at,end_at,timezone_offset,boundary_complete,"
                "title,text,actors_json,tags_json,facets_json,origin_ref,"
                "trust_level,egress_policy,routing_flags,content_hash,metadata_hash,excluded,excluded_reason) "
                "VALUES (?,?,?,?,0,?,?, ?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                (ev.id, 1, seq, ck, now, now, *common),
            )
            return (ev.id, seq, ck)

        was_deleted = int(prev["deleted"]) == 1
        content_changed = prev["content_hash"] != content_hash
        meta_changed = prev["metadata_hash"] != metadata_hash
        if not was_deleted and not content_changed and not meta_changed and not eff_excl:
            return None

        seq = self._next_seq_in_tx()
        ck = "tombstoned" if eff_excl else ("content_updated" if (was_deleted or content_changed) else "metadata_updated")
        self.db.execute(
            "UPDATE stream_events SET revision=?,ingest_seq=?,change_kind=?,deleted=0,updated_at=?,"
            "modality=?,channel=?,device_id=?,start_at=?,end_at=?,timezone_offset=?,boundary_complete=?,"
            "title=?,text=?,actors_json=?,tags_json=?,facets_json=?,origin_ref=?,"
            "trust_level=?,egress_policy=?,routing_flags=?,content_hash=?,metadata_hash=?,excluded=?,excluded_reason=? "
            "WHERE id=?",
            (int(prev["revision"]) + 1, seq, ck, now, *common, ev.id),
        )
        return (ev.id, seq, ck)

    def upsert_events(self, events: Sequence[StreamEventWrite]) -> list[tuple[str, int, ChangeKind]]:
        if not events:
            return []
        now = time.time()
        committed: list[tuple[str, int, ChangeKind]] = []
        with self.write():
            for ev in events:
                if (res := self._upsert_one_in_tx(ev, now)) is not None:
                    committed.append(res)
        return committed

    def replace_events(
        self, tombstone_ids: Sequence[str], replacements: Sequence[StreamEventWrite],
    ) -> list[tuple[str, int, ChangeKind]]:
        now = time.time()
        committed: list[tuple[str, int, ChangeKind]] = []
        keep = {ev.id for ev in replacements}
        with self.write():
            for tid in tombstone_ids:
                if tid not in keep and (seq := self._tombstone_id_in_tx(tid, now)) is not None:
                    committed.append((tid, seq, "tombstoned"))
            for ev in replacements:
                if (res := self._upsert_one_in_tx(ev, now)) is not None:
                    committed.append(res)
        return committed

    def soft_delete_events(self, event_ids: Sequence[str]) -> list[tuple[str, int]]:
        if not event_ids:
            return []
        now = time.time()
        deleted: list[tuple[str, int]] = []
        with self.write():
            for eid in event_ids:
                if (seq := self._tombstone_id_in_tx(eid, now)) is not None:
                    deleted.append((eid, seq))
        return deleted

    def soft_delete_by_origin_prefix(self, origin_prefix: str, *, modality: str | None = None) -> int:
        if not isinstance(origin_prefix, str) or not origin_prefix:
            raise ValueError("origin_prefix must be non-empty")
        if modality is not None and modality not in VALID_MODALITIES:
            raise ValueError(f"Invalid modality: {modality}")
        clauses = ["deleted=0", "excluded=0", "origin_ref LIKE ? ESCAPE '\\'"]
        params: list[Any] = [_escape_like_prefix(origin_prefix)]
        if modality is not None:
            clauses.append("modality=?")
            params.append(modality)
        now = time.time()
        affected = 0
        with self.write():
            for r in self.db.execute(f"SELECT id FROM stream_events WHERE {' AND '.join(clauses)}", params).fetchall():
                if self._tombstone_id_in_tx(r["id"], now) is not None:
                    affected += 1
        return affected

    def exclude_event(self, event_id: str, *, reason: str = "user_forget") -> bool:
        with self.write():
            return self._tombstone_id_in_tx(event_id, time.time(), exclude_reason=reason) is not None

    def active_ids_by_prefix(self, prefix: str, *, modality: str | None = None, by_origin: bool = False) -> list[str]:
        col = "origin_ref" if by_origin else "id"
        clauses = ["deleted=0", "excluded=0", f"{col} LIKE ? ESCAPE '\\'"]
        params: list[Any] = [_escape_like_prefix(prefix)]
        if modality is not None:
            clauses.append("modality=?")
            params.append(modality)
        rows = self.db.execute(f"SELECT id FROM stream_events WHERE {' AND '.join(clauses)}", params).fetchall()
        return [str(r["id"]) for r in rows]

    def query_window(
        self,
        start_at: float,
        end_at: float,
        *,
        egress_allowed: Sequence[EgressPolicy],
        modalities: Sequence[Modality] | None = None,
        channels: Sequence[str] | None = None,
        min_trust: TrustLevel | None = None,
        include_incomplete: bool = True,
        limit: int = 200,
        cursor: str | None = None,
        order: Literal["asc", "desc"] = "asc",
    ) -> dict[str, Any]:
        s_ts, e_ts = _finite_ts(start_at, "start_at"), _finite_ts(end_at, "end_at")
        if e_ts < s_ts:
            raise ValueError("end_at cannot precede start_at")
        egress = _validate_egress_allowed(egress_allowed)
        if type(limit) is not int or not 1 <= limit <= 500:
            raise ValueError("limit must be an integer in 1..500")
        if order not in ("asc", "desc"):
            raise ValueError("order must be 'asc' or 'desc'")

        clauses = ["deleted=0", "excluded=0", "start_at<=?", "end_at>=?", f"egress_policy IN ({','.join('?' for _ in egress)})"]
        params: list[Any] = [e_ts, s_ts, *egress]
        if modalities:
            mods = _check_enum_seq(list(modalities), VALID_MODALITIES, "modalities")
            clauses.append(f"modality IN ({','.join('?' for _ in mods)})")
            params.extend(mods)
        if channels:
            chs = tuple(dict.fromkeys(str(c) for c in channels if c))
            if chs:
                clauses.append(f"channel IN ({','.join('?' for _ in chs)})")
                params.extend(chs)
        if min_trust is not None:
            if min_trust not in TRUST_RANK:
                raise ValueError(f"Invalid min_trust: {min_trust}")
            allowed_trusts = tuple(t for t, r in TRUST_RANK.items() if r >= TRUST_RANK[min_trust])
            clauses.append(f"trust_level IN ({','.join('?' for _ in allowed_trusts)})")
            params.extend(allowed_trusts)
        if not include_incomplete:
            clauses.append("boundary_complete=1")
        if cursor:
            c_start, c_id = _decode_window_cursor(cursor)
            op = ">" if order == "asc" else "<"
            clauses.append(f"(start_at {op} ? OR (start_at = ? AND id > ?))")
            params.extend([c_start, c_start, c_id])

        order_sql = "start_at ASC, id ASC" if order == "asc" else "start_at DESC, id ASC"
        rows = self.db.execute(
            f"SELECT * FROM stream_events WHERE {' AND '.join(clauses)} ORDER BY {order_sql} LIMIT ?",
            [*params, limit + 1],
        ).fetchall()
        has_more = len(rows) > limit
        events = [_row_to_event(r) for r in rows[:limit]]
        next_cursor = _encode_window_cursor(events[-1].start_at, events[-1].id) if (has_more and events) else None
        return {"events": events, "has_more": has_more, "next_cursor": next_cursor}

    def get_cursor(self, consumer: str) -> tuple[int, dict[str, Any]]:
        row = self.db.execute("SELECT last_ingest_seq, state_json FROM stream_cursors WHERE consumer=?", (consumer,)).fetchone()
        if row is None:
            return 0, {}
        return int(row["last_ingest_seq"]), _load_json(row["state_json"], dict, {})

    def _write_cursor(self, consumer: str, ingest_seq: int, state: dict[str, Any] | None, *, exact: bool) -> None:
        if type(ingest_seq) is not int or ingest_seq < 0:
            raise ValueError("ingest_seq must be a non-negative integer")
        with self.write():
            prev_seq, prev_state = self.get_cursor(consumer)
            final_seq = ingest_seq if exact else max(prev_seq, ingest_seq)
            final_state = (state or {}) if exact else (prev_state if state is None else state)
            self.db.execute(
                "INSERT INTO stream_cursors(consumer, last_ingest_seq, state_json, updated_at) VALUES(?,?,?,?) "
                "ON CONFLICT(consumer) DO UPDATE SET last_ingest_seq=excluded.last_ingest_seq, "
                "state_json=excluded.state_json, updated_at=excluded.updated_at",
                (consumer, final_seq, canonical_json(final_state), time.time()),
            )

    def ack_cursor(self, consumer: str, ingest_seq: int, *, state: dict[str, Any] | None = None) -> None:
        self._write_cursor(consumer, ingest_seq, state, exact=False)

    def set_cursor_exact(self, consumer: str, ingest_seq: int, *, state: dict[str, Any] | None = None) -> None:
        self._write_cursor(consumer, ingest_seq, state, exact=True)

    def pull_since(
        self,
        consumer: str,
        *,
        egress_allowed: Sequence[EgressPolicy],
        routing_flag: RoutingFlag | None = None,
        modalities: Sequence[Modality] | None = None,
        change_kinds: Sequence[ChangeKind] | None = None,
        include_tombstones: bool = False,
        after_seq: int | None = None,
        limit: int = 100,
    ) -> dict[str, Any]:
        egress = _validate_egress_allowed(egress_allowed)
        if routing_flag is not None and routing_flag not in VALID_ROUTING_FLAGS:
            raise ValueError(f"Invalid routing_flag: {routing_flag}")
        if after_seq is not None and (type(after_seq) is not int or after_seq < 0):
            raise ValueError("after_seq must be a non-negative integer")
        if type(limit) is not int or not 1 <= limit <= 500:
            raise ValueError("limit must be an integer in 1..500")
        stored_seq, state = self.get_cursor(consumer)
        last_seq = stored_seq if after_seq is None else after_seq
        snapshot_max = self.max_ingest_seq()
        if snapshot_max <= last_seq:
            return {"events": [], "last_ingest_seq": last_seq, "next_ingest_seq": last_seq, "has_more": False, "state": state}

        clauses = ["ingest_seq > ?", "ingest_seq <= ?", f"egress_policy IN ({','.join('?' for _ in egress)})"]
        params: list[Any] = [last_seq, snapshot_max, *egress]
        if not include_tombstones:
            clauses.extend(["deleted=0", "excluded=0"])
        if modalities:
            mods = _check_enum_seq(list(modalities), VALID_MODALITIES, "modalities")
            clauses.append(f"modality IN ({','.join('?' for _ in mods)})")
            params.extend(mods)
        if change_kinds:
            cks = _check_enum_seq(list(change_kinds), VALID_CHANGE_KINDS, "change_kinds")
            clauses.append(f"change_kind IN ({','.join('?' for _ in cks)})")
            params.extend(cks)
        if routing_flag is not None:
            flag_cond = "(',' || routing_flags || ',') LIKE ?"
            clauses.append(f"(deleted=1 OR excluded=1 OR {flag_cond})" if include_tombstones else flag_cond)
            params.append(f"%,{routing_flag},%")

        rows = self.db.execute(
            f"SELECT * FROM stream_events WHERE {' AND '.join(clauses)} ORDER BY ingest_seq ASC LIMIT ?",
            [*params, limit + 1],
        ).fetchall()
        has_more = len(rows) > limit
        events = [_row_to_event(r) for r in rows[:limit]]
        next_seq = events[-1].ingest_seq if has_more else max(last_seq, snapshot_max)
        return {"events": events, "last_ingest_seq": last_seq, "next_ingest_seq": next_seq, "has_more": has_more, "state": state}

    def read_event(
        self,
        event_id: str,
        *,
        egress_allowed: Sequence[EgressPolicy],
        expected_revision: int | None = None,
        offset: int = 0,
        limit: int = 12_000,
    ) -> dict[str, Any]:
        egress = _validate_egress_allowed(egress_allowed)
        if not isinstance(event_id, str) or not event_id:
            raise ValueError("event_id is required")
        if type(offset) is not int or offset < 0:
            raise ValueError("offset must be a non-negative integer")
        if type(limit) is not int or not 1 <= limit <= 24_000:
            raise ValueError("limit must be an integer in 1..24000")
        row = self.db.execute("SELECT * FROM stream_events WHERE id=?", (event_id,)).fetchone()
        if row is None or int(row["deleted"]) == 1 or int(row["excluded"]) == 1:
            raise KeyError(f"Stream event not found or excluded: {event_id}")
        if str(row["egress_policy"]) not in egress:
            raise PermissionError(f"Stream event {event_id} egress_policy={row['egress_policy']} is not permitted")
        ev = _row_to_event(row)
        if expected_revision is not None and ev.revision != int(expected_revision):
            raise ValueError(f"Stream event revision mismatch: expected {expected_revision}, got {ev.revision}")
        total = len(ev.text)
        if offset > total:
            raise ValueError("offset exceeds stream event text length")
        chunk = ev.text[offset : offset + limit]
        end_pos = offset + len(chunk)
        result = ev.to_dict(include_text=False)
        result.update({
            "text": chunk, "offset": offset, "total_characters": total,
            "next_offset": end_pos if end_pos < total else None,
            "truncated": offset > 0 or end_pos < total,
        })
        return result

    def get_events_by_ids(
        self,
        event_ids: Sequence[str],
        *,
        egress_allowed: Sequence[EgressPolicy],
    ) -> list[StreamEvent]:
        egress = _validate_egress_allowed(egress_allowed)
        ordered_ids = list(dict.fromkeys(str(eid) for eid in event_ids if eid))
        if not ordered_ids:
            return []
        by_id: dict[str, StreamEvent] = {}
        egress_ph = ",".join("?" for _ in egress)
        for i in range(0, len(ordered_ids), 400):
            chunk = ordered_ids[i : i + 400]
            id_ph = ",".join("?" for _ in chunk)
            rows = self.db.execute(
                f"SELECT * FROM stream_events WHERE deleted=0 AND excluded=0 "
                f"AND egress_policy IN ({egress_ph}) AND id IN ({id_ph})",
                [*egress, *chunk],
            ).fetchall()
            for r in rows:
                ev = _row_to_event(r)
                by_id[ev.id] = ev
        return [by_id[eid] for eid in ordered_ids if eid in by_id]

    def count_by_modality(self, *, egress_allowed: Sequence[EgressPolicy]) -> dict[str, int]:
        egress = _validate_egress_allowed(egress_allowed)
        rows = self.db.execute(
            f"SELECT modality, COUNT(*) AS cnt FROM stream_events "
            f"WHERE deleted=0 AND excluded=0 AND egress_policy IN ({','.join('?' for _ in egress)}) GROUP BY modality",
            list(egress),
        ).fetchall()
        return {str(r["modality"]): int(r["cnt"]) for r in rows}

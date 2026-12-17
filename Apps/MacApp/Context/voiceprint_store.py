"""Mac-native Voiceprint Roster, Speaker Locking, Auto-Adaptation, Unclaimed Guests, and Historical Rematch.

Combines:
  - SpeechRoster's clean open-set locking policy (`threshold + margin`, explicit separation of
    `assign` vs `enroll_voiceprint`, and clean center-cropped voice windows)
  - MoMo's multi-subcenter speaker profiles (up to 3 spherical k-means prototypes per person),
    shared-channel cone centering (`VoiceprintCone`), cross-person chimera sanitization,
    medoid outlier filtering, negative rejection veto (`best - neg >= 0.05`), gated online
    voiceprint auto-adaptation (`auto_adapt`), recurring unclaimed guest aggregation & claiming,
    and cross-window session cluster continuity with `cannot-link` protection.

All embeddings are 192-d L2-normalized float32 vectors produced by ReDimNet2+ LMFT B6 CoreML.
"""
from __future__ import annotations

import datetime as _dt
import hashlib
import json
import math
import re
import sqlite3
import struct
import time
import uuid
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from transcript_speakers import classify_transcript_span, is_anonymous_speaker_label

EMBEDDING_DIM = 192
MAX_SUBCENTERS = 3
DEFAULT_LOCK_THRESHOLD = 0.56
DEFAULT_LOCK_MARGIN = 0.08
DEFAULT_NEGATIVE_MARGIN = 0.05
DEFAULT_SESSION_MERGE_THRESHOLD = 0.62

# Strict guardrails for gated online voiceprint adaptation (`source_kind='auto_adapt'`).
AUTO_ADAPT_MIN_SCORE = 0.68
AUTO_ADAPT_MIN_MARGIN = 0.12
AUTO_ADAPT_MIN_CLEAN_SECONDS = 3.0
AUTO_ADAPT_MIN_SNR_DB = 10.0
AUTO_ADAPT_MAX_DUP_SIM = 0.93
AUTO_ADAPT_MAX_NEG_SIM = 0.50
AUTO_ADAPT_MIN_NEG_GAP = 0.12
AUTO_ADAPT_MAX_SAMPLES = 12

# Cross-recording recurring unclaimed guest clustering guardrails.
GUEST_CLUSTER_THRESHOLD = 0.60
GUEST_DISMISS_THRESHOLD = 0.62
GUEST_MIN_CLEAN_SECONDS = 1.5
GUEST_DEFAULT_LOOKBACK_DAYS = 90
GUEST_MAX_PREVIEW_SECONDS = 6.0


@dataclass(frozen=True)
class VoiceprintCone:
    """Shared channel/reverberation direction removed before far-field speaker scoring."""

    mean: list[float]
    strength: float

    def center(self, vec: list[float]) -> list[float] | None:
        if len(vec) != len(self.mean) or len(vec) != EMBEDDING_DIM:
            return None
        if self.strength <= 0.0:
            return _l2_normalize(vec)
        shifted = [vec[i] - self.strength * self.mean[i] for i in range(EMBEDDING_DIM)]
        norm = math.sqrt(sum(x * x for x in shifted))
        if not math.isfinite(norm) or norm <= 1e-6:
            return None
        inv = 1.0 / norm
        return [x * inv for x in shifted]


def _source_kind_weight_multiplier(source_kind: str | None) -> float:
    kind = str(source_kind or "").strip().lower()
    if kind == "auto_adapt":
        return 0.55
    if kind == "auto_claim":
        return 0.70
    if kind in ("transcript_bind", "transcript_confirm"):
        return 1.0
    return 1.25


def _is_anchor_source_kind(source_kind: str | None) -> bool:
    kind = str(source_kind or "").strip().lower()
    return kind not in ("transcript_bind", "transcript_confirm", "auto_adapt", "auto_claim")


def _norm_person_key(name: str | None) -> str:
    import unicodedata

    return unicodedata.normalize("NFKC", str(name or "")).strip().casefold()


def _is_anonymous_or_generic_name(name: str | None) -> bool:
    clean = str(name or "").strip()
    if not clean or clean in ("我", "本人", "说话人", "发言人", "身份待确认", "未知", "陌生人"):
        return True
    return bool(re.fullmatch(r"(?:说话人|发言人|speaker|spk)\s*[-#]?\s*(?:\d+|[a-z])", clean, re.IGNORECASE))


def _cluster_half_key(tag: str | None) -> str:
    s = str(tag or "")
    idx = s.rfind("_")
    return s[:idx] if s.startswith("B") and idx > 0 else "B1"


_VOICEPRINT_SCHEMA_STATEMENTS: tuple[str, ...] = (
    """
    CREATE TABLE IF NOT EXISTS voice_profiles (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        is_owner INTEGER NOT NULL DEFAULT 0,
        aliases TEXT NOT NULL DEFAULT '[]',
        memory_file TEXT,
        notes TEXT NOT NULL DEFAULT '',
        created_at REAL NOT NULL,
        updated_at REAL NOT NULL
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS voice_embeddings (
        id TEXT PRIMARY KEY,
        profile_id TEXT NOT NULL REFERENCES voice_profiles(id) ON DELETE CASCADE,
        source_kind TEXT NOT NULL,
        source_device TEXT NOT NULL DEFAULT 'mac',
        embedding BLOB NOT NULL,
        dim INTEGER NOT NULL DEFAULT 192,
        clean_seconds REAL NOT NULL DEFAULT 0.0,
        snr_db REAL NOT NULL DEFAULT 0.0,
        clip_relative_path TEXT,
        origin_source_id TEXT,
        origin_span_id TEXT,
        created_at REAL NOT NULL
    )
    """,
    "CREATE INDEX IF NOT EXISTS idx_voice_embeddings_profile ON voice_embeddings(profile_id)",
    """
    CREATE TABLE IF NOT EXISTS voice_rejections (
        id TEXT PRIMARY KEY,
        profile_id TEXT NOT NULL REFERENCES voice_profiles(id) ON DELETE CASCADE,
        embedding BLOB NOT NULL,
        source_id TEXT,
        cluster_key TEXT,
        reason TEXT NOT NULL DEFAULT '',
        created_at REAL NOT NULL
    )
    """,
    "CREATE INDEX IF NOT EXISTS idx_voice_rejections_profile ON voice_rejections(profile_id)",
    """
    CREATE TABLE IF NOT EXISTS voice_guest_dismissals (
        id TEXT PRIMARY KEY,
        embedding BLOB NOT NULL,
        created_at REAL NOT NULL
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS session_speaker_clusters (
        source_id TEXT NOT NULL,
        cluster_key TEXT NOT NULL,
        window_id TEXT NOT NULL DEFAULT '',
        raw_speaker_tag TEXT NOT NULL DEFAULT '',
        embedding BLOB,
        clean_seconds REAL NOT NULL DEFAULT 0.0,
        snr_db REAL NOT NULL DEFAULT 0.0,
        sample_start_sec REAL NOT NULL DEFAULT 0.0,
        sample_end_sec REAL NOT NULL DEFAULT 0.0,
        matched_profile_id TEXT REFERENCES voice_profiles(id) ON DELETE SET NULL,
        matched_name TEXT,
        match_score REAL,
        match_margin REAL,
        locked_by_user INTEGER NOT NULL DEFAULT 0,
        span_ids TEXT NOT NULL DEFAULT '[]',
        updated_at REAL NOT NULL,
        PRIMARY KEY(source_id, cluster_key)
    )
    """,
    "CREATE INDEX IF NOT EXISTS idx_clusters_profile ON session_speaker_clusters(matched_profile_id)",
    "CREATE INDEX IF NOT EXISTS idx_clusters_source ON session_speaker_clusters(source_id)",
    "CREATE INDEX IF NOT EXISTS idx_clusters_unmatched_updated ON session_speaker_clusters(matched_profile_id, updated_at DESC)",
)


def init_voiceprint_schema(db: sqlite3.Connection) -> None:
    """Initializes voiceprint tables/indexes without calling `executescript()` (which implicitly
    commits any enclosing transaction if called inside `store.write()`)."""
    for stmt in _VOICEPRINT_SCHEMA_STATEMENTS:
        db.execute(stmt)


def has_acoustic_cross_day_recurrence_readonly(
    db: sqlite3.Connection,
    source_id: str,
    span_ids: list[str],
    existing_days: set[_dt.date],
) -> bool:
    """Pure read-only check for cross-day acoustic recurrence; never runs DDL or writes."""
    if not db.execute(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name='session_speaker_clusters'"
    ).fetchone():
        return False
    wanted = {str(s).lower() for s in (span_ids or []) if str(s).strip()}
    if not wanted:
        return False
    seed_vecs: list[list[float]] = []
    for row in db.execute(
        """
        SELECT embedding, span_ids FROM session_speaker_clusters
        WHERE source_id=? AND matched_profile_id IS NULL AND embedding IS NOT NULL
        """,
        (source_id,),
    ).fetchall():
        c_spans = {str(s).lower() for s in json.loads(row["span_ids"] or "[]")}
        if c_spans & wanted:
            v = unpack_embedding(row["embedding"])
            if v is not None:
                seed_vecs.append(v)
    if not seed_vecs:
        return False

    other_rows = db.execute(
        """
        SELECT c.source_id, c.embedding, c.updated_at, s.payload
        FROM session_speaker_clusters c
        JOIN sources s ON s.id = c.source_id
        WHERE c.source_id != ?
          AND s.deleted = 0
          AND c.matched_profile_id IS NULL
          AND c.embedding IS NOT NULL
          AND c.clean_seconds >= ?
        ORDER BY c.updated_at DESC
        LIMIT 300
        """,
        (source_id, GUEST_MIN_CLEAN_SECONDS),
    ).fetchall()
    for row in other_rows:
        ov = unpack_embedding(row["embedding"])
        if ov is None:
            continue
        if max(cosine(sv, ov) for sv in seed_vecs) < GUEST_CLUSTER_THRESHOLD:
            continue
        try:
            payload = json.loads(row["payload"])
        except Exception:
            continue
        ts = float(payload.get("recorded_at") or row["updated_at"] or 0.0)
        if ts <= 0:
            continue
        day = _dt.datetime.fromtimestamp(ts).date()
        if day not in existing_days:
            return True
    return False


def pack_embedding(vec: list[float]) -> bytes:
    if len(vec) != EMBEDDING_DIM:
        raise ValueError(f"Expected {EMBEDDING_DIM}-d embedding, got {len(vec)}")
    norm_sq = sum(float(x) * float(x) for x in vec)
    if not math.isfinite(norm_sq) or norm_sq <= 1e-12:
        raise ValueError("Zero or non-finite embedding vector")
    inv = 1.0 / math.sqrt(norm_sq)
    normed = [float(x) * inv for x in vec]
    return struct.pack(f"<{EMBEDDING_DIM}f", *normed)


def unpack_embedding(blob: bytes | None) -> list[float] | None:
    if not blob:
        return None
    expected = EMBEDDING_DIM * 4
    if len(blob) != expected:
        return None
    return list(struct.unpack(f"<{EMBEDDING_DIM}f", blob))


def cosine(a: list[float], b: list[float]) -> float:
    dot = 0.0
    for x, y in zip(a, b):
        dot += x * y
    return max(-1.0, min(1.0, dot))


def _l2_normalize(vec: list[float]) -> list[float]:
    n = math.sqrt(sum(x * x for x in vec))
    if n <= 1e-12:
        return vec
    inv = 1.0 / n
    return [x * inv for x in vec]


def _filter_medoid_outliers(
    vectors: list[list[float]],
    weights: list[float] | None = None,
    min_keep: int = 3,
) -> tuple[list[list[float]], list[float]]:
    """Removes noisy enrollment outliers when >= 4 samples exist for a person."""
    w = list(weights[: len(vectors)]) if weights and len(weights) >= len(vectors) else [1.0] * len(vectors)
    if len(vectors) <= min_keep:
        return vectors, w
    n = len(vectors)
    avg_sims = []
    for i in range(n):
        num = 0.0
        den = 0.0
        for j in range(n):
            if j == i:
                continue
            num += w[j] * cosine(vectors[i], vectors[j])
            den += w[j]
        avg_sims.append((num / den if den > 0 else 0.0, i))
    medoid_idx = max(avg_sims, key=lambda pair: pair[0])[1]
    medoid = vectors[medoid_idx]
    kept_v: list[list[float]] = []
    kept_w: list[float] = []
    for vec, wt in zip(vectors, w):
        if cosine(vec, medoid) >= 0.40:
            kept_v.append(vec)
            kept_w.append(wt)
    if len(kept_v) >= min_keep:
        return kept_v, kept_w
    return vectors, w


def _weighted_unit_mean(vectors: list[list[float]], weights: list[float] | None = None) -> list[float] | None:
    if not vectors:
        return None
    w = weights[: len(vectors)] if weights and len(weights) >= len(vectors) else [1.0] * len(vectors)
    acc = [0.0] * EMBEDDING_DIM
    for vec, wt in zip(vectors, w):
        for i in range(EMBEDDING_DIM):
            acc[i] += vec[i] * wt
    norm = math.sqrt(sum(x * x for x in acc))
    if not math.isfinite(norm) or norm <= 1e-12:
        return None
    inv = 1.0 / norm
    return [x * inv for x in acc]


def build_bank_cone(samples_by_profile: dict[str, list[dict[str, Any]]]) -> VoiceprintCone | None:
    """Detects a shared reverberant/far-field channel cone across >= 3 enrolled speaker profiles.

    Mirrors iPhone Archive `VoiceprintMatcher.bankCone`: activates only when all enrolled speakers
    cluster in a shared narrow cone (min pairwise >= 0.35 and mean norm >= 0.76).
    """
    if len(samples_by_profile) < 3:
        return None
    person_means: list[list[float]] = []
    for items in samples_by_profile.values():
        vecs = [it["vec"] for it in items]
        wts = [it["weight"] for it in items]
        m = _weighted_unit_mean(vecs, wts)
        if m is not None:
            person_means.append(m)
    if len(person_means) < 3:
        return None
    min_pairwise = 1.0
    for i in range(len(person_means)):
        for j in range(i + 1, len(person_means)):
            min_pairwise = min(min_pairwise, cosine(person_means[i], person_means[j]))
    if min_pairwise < 0.35:
        return None
    inv_count = 1.0 / float(len(person_means))
    mean = [0.0] * EMBEDDING_DIM
    for pm in person_means:
        for d in range(EMBEDDING_DIM):
            mean[d] += pm[d] * inv_count
    cone_norm = math.sqrt(sum(x * x for x in mean))
    if not math.isfinite(cone_norm) or cone_norm < 0.76:
        return None
    strength = min(0.90, (cone_norm - 0.72) / 0.20 * 0.90)
    return VoiceprintCone(mean=mean, strength=strength)


def _consensus_centroid(items: list[dict[str, Any]], cone: VoiceprintCone | None = None) -> list[float] | None:
    projected: list[list[float]] = []
    weights: list[float] = []
    for it in items:
        v = cone.center(it["vec"]) if cone is not None else _l2_normalize(it["vec"])
        if v is not None:
            projected.append(v)
            weights.append(float(it["weight"]))
    if not projected:
        return None
    if len(projected) <= 2:
        return _weighted_unit_mean(projected, weights)
    # Spherical medoid with weighted peer agreement
    medoid_idx = 0
    best_agreement = -2.0
    for i in range(len(projected)):
        num = 0.0
        den = 0.0
        for j in range(len(projected)):
            if j == i:
                continue
            num += weights[j] * cosine(projected[i], projected[j])
            den += weights[j]
        score = num / den if den > 0 else 0.0
        if score > best_agreement:
            best_agreement = score
            medoid_idx = i
    medoid = projected[medoid_idx]
    inlier_floor = 0.25 if cone is not None else 0.36
    inliers = [i for i, vec in enumerate(projected) if cosine(vec, medoid) >= inlier_floor]
    pool = inliers if inliers else list(range(len(projected)))
    return _weighted_unit_mean([projected[i] for i in pool], [weights[i] for i in pool]) or medoid


def sanitize_profile_samples(
    samples_by_profile: dict[str, list[dict[str, Any]]],
    cone: VoiceprintCone | None = None,
) -> dict[str, list[dict[str, Any]]]:
    """Filters cross-person contaminated samples (e.g. mixed-turn bindings or drifted adapts)
    whose embedding aligns more closely with another enrolled person's consensus core.

    Always preserves at least one fallback sample per profile and gives manual enrollment anchors
    stricter protection against accidental pruning.
    """
    if len(samples_by_profile) < 2:
        return samples_by_profile
    cores: dict[str, list[float]] = {}
    for pid, items in samples_by_profile.items():
        core = _consensus_centroid(items, cone=cone)
        if core is not None:
            cores[pid] = core
    if len(cores) < 2:
        return samples_by_profile

    out: dict[str, list[dict[str, Any]]] = {}
    for pid, items in samples_by_profile.items():
        if len(items) < 2 or pid not in cores:
            out[pid] = items
            continue
        self_core = cores[pid]
        filtered: list[dict[str, Any]] = []
        best_fallback = items[0]
        best_margin = -1e9
        for idx, item in enumerate(items):
            is_anchor = _is_anchor_source_kind(item.get("source_kind"))
            if cone is not None:
                c_vec = cone.center(item["vec"])
                if c_vec is None:
                    continue
                self_sim = cosine(c_vec, self_core)
                other_sim = max((cosine(c_vec, oc) for opid, oc in cores.items() if opid != pid), default=-1.0)
                margin = self_sim - other_sim
                if margin > best_margin:
                    best_margin = margin
                    best_fallback = item
                if is_anchor:
                    # Keep explicit manual enrollment anchors unless egregiously cross-person.
                    is_bad = other_sim >= 0.45 and other_sim >= self_sim + 0.12
                    if not is_bad:
                        filtered.append(item)
                elif self_sim >= 0.15 and self_sim >= other_sim + 0.06:
                    filtered.append(item)
            else:
                peer_num = 0.0
                peer_den = 0.0
                for j, other_item in enumerate(items):
                    if j == idx:
                        continue
                    w = float(other_item["weight"])
                    peer_num += w * cosine(item["vec"], other_item["vec"])
                    peer_den += w
                self_sim = peer_num / peer_den if peer_den > 0 else cosine(item["vec"], self_core)
                other_sim = max((cosine(item["vec"], oc) for opid, oc in cores.items() if opid != pid), default=-1.0)
                margin = self_sim - other_sim
                if margin > best_margin:
                    best_margin = margin
                    best_fallback = item
                if is_anchor:
                    is_chimera = other_sim >= 0.62 and other_sim >= self_sim + 0.10
                else:
                    is_chimera = other_sim >= 0.52 and other_sim >= self_sim - 0.02
                if not is_chimera:
                    filtered.append(item)
        out[pid] = filtered if filtered else [best_fallback]
    return out


def build_profile_subcenters(
    vectors: list[list[float]],
    weights: list[float] | None = None,
    max_k: int = MAX_SUBCENTERS,
) -> list[list[float]]:
    """Builds up to 3 spherical k-means prototypes (handles near-field phone vs far-field watch acoustics)."""
    if not vectors:
        return []
    clean, clean_w = _filter_medoid_outliers(vectors, weights=weights)
    if len(clean) == 1:
        return [_l2_normalize(clean[0])]
    if len(clean) <= 3:
        # Compute weighted mean centroid plus individual distinct prototypes when samples diverge across mics
        centroid = _weighted_unit_mean(clean, clean_w) or _l2_normalize(clean[0])
        centers = [centroid]
        for vec in clean:
            if all(cosine(vec, c) < 0.86 for c in centers) and len(centers) < max_k:
                centers.append(_l2_normalize(vec))
        return centers

    k = min(max_k, max(1, len(clean) // 2))
    # Deterministic farthest-first seeding starting from highest-weight exemplar
    seed_idx = max(range(len(clean)), key=lambda i: clean_w[i])
    centers = [_l2_normalize(clean[seed_idx])]
    while len(centers) < k:
        best_idx = 0
        best_max_sim = 2.0
        for idx, vec in enumerate(clean):
            ms = max(cosine(vec, c) for c in centers)
            if ms < best_max_sim:
                best_max_sim = ms
                best_idx = idx
        if best_max_sim > 0.88:
            break
        centers.append(_l2_normalize(clean[best_idx]))

    # 8 iterations of weighted spherical k-means
    for _ in range(8):
        buckets: list[list[tuple[list[float], float]]] = [[] for _ in range(len(centers))]
        for vec, wt in zip(clean, clean_w):
            bi = max(range(len(centers)), key=lambda ci: cosine(vec, centers[ci]))
            buckets[bi].append((vec, wt))
        new_centers = []
        for ci, bucket in enumerate(buckets):
            if not bucket:
                new_centers.append(centers[ci])
                continue
            acc = [0.0] * EMBEDDING_DIM
            for vec, wt in bucket:
                for d in range(EMBEDDING_DIM):
                    acc[d] += vec[d] * wt
            new_centers.append(_l2_normalize(acc))
        centers = new_centers
    return centers


_VOICEPRINT_SCHEMA_READY_PATHS: set[str] = set()


class VoiceprintStore:
    """High-level voiceprint roster, open-set speaker locking, and fast historical rematch."""

    def __init__(self, context_store, data_dir: Path | None = None):
        self.store = context_store
        self.db = context_store.db
        self.data_dir = Path(data_dir) if data_dir else context_store.directory.parent
        self.clips_dir = context_store.directory / "voiceprints"
        db_key = str((context_store.directory / "context.sqlite").resolve())
        if not getattr(context_store, "_voiceprint_schema_ready", False):
            if db_key not in _VOICEPRINT_SCHEMA_READY_PATHS:
                self.clips_dir.mkdir(parents=True, exist_ok=True)
                init_voiceprint_schema(self.db)
                _VOICEPRINT_SCHEMA_READY_PATHS.add(db_key)
            context_store._voiceprint_schema_ready = True

    # ------------------------------------------------------------------
    # Profile CRUD & Sample Management
    # ------------------------------------------------------------------

    def list_profiles(self, *, compact: bool = False) -> list[dict[str, Any]]:
        rows = self.db.execute(
            """
            SELECT p.*,
                   COUNT(e.id) AS sample_count,
                   COALESCE(SUM(e.clean_seconds), 0.0) AS total_clean_seconds,
                   COALESCE(SUM(CASE WHEN e.source_kind NOT IN ('auto_adapt', 'auto_claim') THEN 1 ELSE 0 END), 0) AS manual_sample_count,
                   COALESCE(SUM(CASE WHEN e.source_kind = 'auto_claim' THEN 1 ELSE 0 END), 0) AS auto_claim_sample_count
            FROM voice_profiles p
            LEFT JOIN voice_embeddings e ON e.profile_id = p.id
            GROUP BY p.id
            ORDER BY p.is_owner DESC, p.updated_at DESC, p.name ASC
            """
        ).fetchall()
        profiles = []
        for r in rows:
            is_auto_claimed = int(r["sample_count"]) > 0 and int(r["manual_sample_count"]) == 0 and int(r["auto_claim_sample_count"]) > 0
            if compact:
                profiles.append(
                    {
                        "id": r["id"],
                        "name": r["name"],
                        "is_owner": bool(r["is_owner"]),
                        "auto_claimed": is_auto_claimed,
                        "aliases": json.loads(r["aliases"] or "[]"),
                        "memory_file": r["memory_file"],
                        "notes": r["notes"] or "",
                        "sample_count": int(r["sample_count"]),
                        "total_clean_seconds": round(float(r["total_clean_seconds"]), 2),
                        "rejection_count": 0,
                        "created_at": r["created_at"],
                        "updated_at": r["updated_at"],
                        "samples": [],
                    }
                )
                continue
            samples = self.db.execute(
                """
                SELECT id, source_kind, source_device, clean_seconds, snr_db,
                       clip_relative_path, origin_source_id, origin_span_id, created_at
                FROM voice_embeddings
                WHERE profile_id = ?
                ORDER BY created_at DESC
                """,
                (r["id"],),
            ).fetchall()
            rej_count = self.db.execute(
                "SELECT COUNT(*) FROM voice_rejections WHERE profile_id = ?", (r["id"],)
            ).fetchone()[0]
            profiles.append(
                {
                    "id": r["id"],
                    "name": r["name"],
                    "is_owner": bool(r["is_owner"]),
                    "auto_claimed": is_auto_claimed,
                    "aliases": json.loads(r["aliases"] or "[]"),
                    "memory_file": r["memory_file"],
                    "notes": r["notes"] or "",
                    "sample_count": int(r["sample_count"]),
                    "total_clean_seconds": round(float(r["total_clean_seconds"]), 2),
                    "rejection_count": int(rej_count),
                    "created_at": r["created_at"],
                    "updated_at": r["updated_at"],
                    "samples": [
                        {
                            "id": s["id"],
                            "source_kind": s["source_kind"],
                            "source_device": s["source_device"],
                            "clean_seconds": round(float(s["clean_seconds"]), 2),
                            "snr_db": round(float(s["snr_db"]), 1),
                            "has_clip": bool(s["clip_relative_path"]),
                            "origin_source_id": s["origin_source_id"],
                            "origin_span_id": s["origin_span_id"],
                            "created_at": s["created_at"],
                        }
                        for s in samples
                    ],
                }
            )
        return profiles

    def get_profile(self, profile_id: str) -> dict[str, Any] | None:
        for p in self.list_profiles():
            if p["id"] == profile_id:
                return p
        return None

    def find_profile_by_name(self, name: str, is_owner: bool | None = None) -> dict[str, Any] | None:
        clean = str(name or "").strip()
        if is_owner is True:
            row = self.db.execute("SELECT id FROM voice_profiles WHERE is_owner=1 LIMIT 1").fetchone()
            if row:
                return self.get_profile(row["id"])
        if not clean:
            return None
        row = self.db.execute(
            "SELECT id FROM voice_profiles WHERE LOWER(name) = LOWER(?) LIMIT 1", (clean,)
        ).fetchone()
        if row:
            return self.get_profile(row["id"])
        return None

    def create_or_update_profile(
        self,
        *,
        profile_id: str | None = None,
        name: str,
        is_owner: bool = False,
        aliases: list[str] | None = None,
        memory_file: str | None = None,
        notes: str | None = None,
    ) -> dict[str, Any]:
        clean_name = "我" if is_owner and not str(name or "").strip() else str(name or "").strip()
        if not clean_name or len(clean_name) > 80:
            raise ValueError("Voice profile name must be 1..80 characters")
        clean_aliases = []
        if aliases is not None:
            seen = set()
            for a in aliases:
                s = str(a or "").strip()
                if s and s.casefold() not in seen and len(s) <= 80:
                    seen.add(s.casefold())
                    clean_aliases.append(s)
        now = time.time()
        touched_sources: set[str] = set()
        with self.store.write():
            if profile_id:
                existing = self.db.execute("SELECT * FROM voice_profiles WHERE id=?", (profile_id,)).fetchone()
                if not existing:
                    raise ValueError(f"Voice profile not found: {profile_id}")
                new_aliases = json.dumps(clean_aliases, ensure_ascii=False) if aliases is not None else existing["aliases"]
                new_mem = (str(memory_file).strip() or None) if memory_file is not None else existing["memory_file"]
                new_notes = notes if notes is not None else existing["notes"]
                if is_owner:
                    self.db.execute("UPDATE voice_profiles SET is_owner=0 WHERE id!=?", (profile_id,))
                self.db.execute(
                    """
                    UPDATE voice_profiles
                    SET name=?, is_owner=?, aliases=?, memory_file=?, notes=?, updated_at=?
                    WHERE id=?
                    """,
                    (clean_name, int(bool(is_owner)), new_aliases, new_mem, new_notes, now, profile_id),
                )
                pid = profile_id
                if existing["name"] != clean_name or bool(existing["is_owner"]) != bool(is_owner):
                    rows = self.db.execute(
                        "SELECT source_id, cluster_key, span_ids FROM session_speaker_clusters WHERE matched_profile_id=?",
                        (profile_id,),
                    ).fetchall()
                    for r in rows:
                        touched_sources.add(r["source_id"])
                        self.db.execute(
                            "UPDATE session_speaker_clusters SET matched_name=?, updated_at=? WHERE source_id=? AND cluster_key=?",
                            (clean_name, now, r["source_id"], r["cluster_key"]),
                        )
                        for sid in json.loads(r["span_ids"] or "[]"):
                            self.db.execute(
                                """INSERT INTO span_speaker_overrides(source_id, span_id, speaker, is_owner, reason, updated_at)
                                   VALUES(?,?,?,?,?,?) ON CONFLICT(source_id, span_id) DO UPDATE SET
                                   speaker=excluded.speaker, is_owner=excluded.is_owner, reason=excluded.reason, updated_at=excluded.updated_at""",
                                (r["source_id"], str(sid).lower(), clean_name, int(bool(is_owner)), "Voice profile renamed", now),
                            )
            else:
                if is_owner:
                    existing_owner = self.db.execute("SELECT id FROM voice_profiles WHERE is_owner=1 LIMIT 1").fetchone()
                    if existing_owner:
                        pid = existing_owner["id"]
                        self.db.execute(
                            """
                            UPDATE voice_profiles
                            SET name=?, aliases=?, memory_file=COALESCE(?, memory_file), notes=COALESCE(?, notes), updated_at=?
                            WHERE id=?
                            """,
                            (
                                clean_name,
                                json.dumps(clean_aliases, ensure_ascii=False),
                                (str(memory_file).strip() or None) if memory_file is not None else None,
                                notes,
                                now,
                                pid,
                            ),
                        )
                    else:
                        pid = str(uuid.uuid4())
                        self.db.execute(
                            """
                            INSERT INTO voice_profiles(id, name, is_owner, aliases, memory_file, notes, created_at, updated_at)
                            VALUES(?,?,?,?,?,?,?,?)
                            """,
                            (
                                pid,
                                clean_name,
                                1,
                                json.dumps(clean_aliases, ensure_ascii=False),
                                (str(memory_file).strip() or None) if memory_file is not None else None,
                                notes or "",
                                now,
                                now,
                            ),
                        )
                else:
                    pid = str(uuid.uuid4())
                    self.db.execute(
                        """
                        INSERT INTO voice_profiles(id, name, is_owner, aliases, memory_file, notes, created_at, updated_at)
                        VALUES(?,?,?,?,?,?,?,?)
                        """,
                        (
                            pid,
                            clean_name,
                            0,
                            json.dumps(clean_aliases, ensure_ascii=False),
                            (str(memory_file).strip() or None) if memory_file is not None else None,
                            notes or "",
                            now,
                            now,
                        ),
                    )
            self.store.advance()
        if touched_sources:
            self.store.refresh_mac_source_speakers(touched_sources)
        return self.get_profile(pid)

    def forget_linked_profiles(self, memory_file: str) -> list[str]:
        rows = self.db.execute(
            "SELECT id FROM voice_profiles WHERE memory_file=? AND is_owner=0", (memory_file,)
        ).fetchall()
        deleted = []
        for row in rows:
            result = self.delete_profile(row["id"], linked_file=memory_file)
            if result["deleted"]:
                deleted.append(row["id"])
        return deleted

    def delete_profile(self, profile_id: str, *, linked_file: str | None = None) -> dict[str, Any]:
        touched_sources: set[str] = set()
        with self.store.write():
            row = self.db.execute(
                "SELECT id, name, memory_file, is_owner FROM voice_profiles WHERE id=?", (profile_id,)
            ).fetchone()
            if linked_file is not None and (not row or row["is_owner"] or row["memory_file"] != linked_file):
                return {"deleted": False, "profile_id": profile_id}
            if not row:
                raise ValueError(f"Voice profile not found: {profile_id}")
            clips = [
                r["clip_relative_path"]
                for r in self.db.execute(
                    "SELECT clip_relative_path FROM voice_embeddings WHERE profile_id=? AND clip_relative_path IS NOT NULL",
                    (profile_id,),
                ).fetchall()
            ]
            cluster_rows = self.db.execute(
                "SELECT source_id, cluster_key, span_ids FROM session_speaker_clusters WHERE matched_profile_id=?",
                (profile_id,),
            ).fetchall()
            now = time.time()
            for cr in cluster_rows:
                touched_sources.add(cr["source_id"])
                for sid in json.loads(cr["span_ids"] or "[]"):
                    self.db.execute(
                        """INSERT INTO span_speaker_overrides(source_id, span_id, speaker, is_owner, reason, updated_at)
                           VALUES(?,?,?,?,?,?) ON CONFLICT(source_id, span_id) DO UPDATE SET
                           speaker=excluded.speaker, is_owner=0, reason=excluded.reason, updated_at=excluded.updated_at""",
                        (cr["source_id"], str(sid).lower(), "说话人", 0, "Voice profile deleted", now),
                    )
            self.db.execute(
                """
                UPDATE session_speaker_clusters
                SET matched_profile_id=NULL, matched_name=NULL, match_score=NULL, match_margin=NULL, locked_by_user=0
                WHERE matched_profile_id=?
                """,
                (profile_id,),
            )
            self.db.execute("DELETE FROM voice_profiles WHERE id=?", (profile_id,))
            self.store.advance()
        if touched_sources:
            self.store.refresh_mac_source_speakers(touched_sources)
        for rel in clips:
            p = self.store.directory / rel
            if p.is_file():
                try:
                    p.unlink()
                except OSError:
                    pass
        return {"deleted": True, "profile_id": profile_id, "name": row["name"]}

    def add_sample(
        self,
        profile_id: str,
        embedding: list[float],
        *,
        source_kind: str = "enrollment",
        source_device: str = "mac",
        clean_seconds: float = 0.0,
        snr_db: float = 0.0,
        clip_bytes: bytes | None = None,
        clip_ext: str = "m4a",
        origin_source_id: str | None = None,
        origin_span_id: str | None = None,
    ) -> dict[str, Any]:
        blob = pack_embedding(embedding)
        sample_id = str(uuid.uuid4())
        rel_path: str | None = None
        if clip_bytes:
            safe_ext = re.sub(r"[^a-zA-Z0-9]", "", clip_ext or "m4a").lower() or "m4a"
            pdir = self.clips_dir / profile_id
            pdir.mkdir(parents=True, exist_ok=True)
            dest = pdir / f"{sample_id}.{safe_ext}"
            dest.write_bytes(clip_bytes)
            rel_path = str(dest.relative_to(self.store.directory))

        now = time.time()
        with self.store.write():
            exists = self.db.execute("SELECT id FROM voice_profiles WHERE id=?", (profile_id,)).fetchone()
            if not exists:
                raise ValueError(f"Voice profile not found: {profile_id}")
            self.db.execute(
                """
                INSERT INTO voice_embeddings(
                    id, profile_id, source_kind, source_device, embedding, dim,
                    clean_seconds, snr_db, clip_relative_path, origin_source_id, origin_span_id, created_at
                ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
                """,
                (
                    sample_id,
                    profile_id,
                    source_kind,
                    source_device,
                    blob,
                    EMBEDDING_DIM,
                    float(clean_seconds),
                    float(snr_db),
                    rel_path,
                    origin_source_id,
                    origin_span_id,
                    now,
                ),
            )
            self.db.execute("UPDATE voice_profiles SET updated_at=? WHERE id=?", (now, profile_id))
            self.store.advance()
        return {
            "sample_id": sample_id,
            "profile_id": profile_id,
            "clean_seconds": round(float(clean_seconds), 2),
            "snr_db": round(float(snr_db), 1),
            "has_clip": bool(rel_path),
        }

    def delete_sample(self, profile_id: str, sample_id: str) -> dict[str, Any]:
        with self.store.write():
            row = self.db.execute(
                "SELECT id, clip_relative_path FROM voice_embeddings WHERE id=? AND profile_id=?",
                (sample_id, profile_id),
            ).fetchone()
            if not row:
                raise ValueError(f"Voice sample not found: {sample_id}")
            self.db.execute("DELETE FROM voice_embeddings WHERE id=?", (sample_id,))
            self.db.execute("UPDATE voice_profiles SET updated_at=? WHERE id=?", (time.time(), profile_id))
            self.store.advance()
        if row["clip_relative_path"]:
            p = self.store.directory / row["clip_relative_path"]
            if p.is_file():
                try:
                    p.unlink()
                except OSError:
                    pass
        return {"deleted": True, "sample_id": sample_id, "profile_id": profile_id}

    def sample_clip_path(self, profile_id: str, sample_id: str) -> Path | None:
        row = self.db.execute(
            "SELECT clip_relative_path FROM voice_embeddings WHERE id=? AND profile_id=?",
            (sample_id, profile_id),
        ).fetchone()
        if not row or not row["clip_relative_path"]:
            return None
        path = (self.store.directory / row["clip_relative_path"]).resolve()
        if not str(path).startswith(str(self.clips_dir.resolve())) or not path.is_file():
            return None
        return path

    # ------------------------------------------------------------------
    # Matching Engine (Multi-Subcenter + Cone Centering + Sanitization + Margin + Negative Veto)
    # ------------------------------------------------------------------

    def _load_profile_prototypes(self) -> list[dict[str, Any]]:
        profiles = self.db.execute("SELECT id, name, is_owner FROM voice_profiles").fetchall()
        if not profiles:
            return []
        meta_by_id = {
            p["id"]: {"id": p["id"], "name": p["name"], "is_owner": bool(p["is_owner"])}
            for p in profiles
        }
        raw_samples_by_profile: dict[str, list[dict[str, Any]]] = {}
        for e in self.db.execute(
            "SELECT profile_id, source_kind, embedding, clean_seconds, snr_db FROM voice_embeddings"
        ).fetchall():
            pid = e["profile_id"]
            if pid not in meta_by_id:
                continue
            v = unpack_embedding(e["embedding"])
            if not v:
                continue
            dur_w = max(0.5, min(6.0, float(e["clean_seconds"] or 2.0)))
            wt = dur_w * _source_kind_weight_multiplier(e["source_kind"])
            raw_samples_by_profile.setdefault(pid, []).append(
                {
                    "vec": v,
                    "weight": wt,
                    "source_kind": e["source_kind"],
                }
            )
        if not raw_samples_by_profile:
            return []

        rejs_by_profile: dict[str, list[list[float]]] = {}
        for r in self.db.execute("SELECT profile_id, embedding FROM voice_rejections").fetchall():
            pid = r["profile_id"]
            if pid not in raw_samples_by_profile:
                continue
            v = unpack_embedding(r["embedding"])
            if v is not None:
                rejs_by_profile.setdefault(pid, []).append(v)

        initial_cone = build_bank_cone(raw_samples_by_profile)
        sanitized = sanitize_profile_samples(raw_samples_by_profile, cone=initial_cone)
        cone = build_bank_cone(sanitized) or initial_cone

        out = []
        for pid, items in sanitized.items():
            meta = meta_by_id[pid]
            vecs = [it["vec"] for it in items]
            wts = [it["weight"] for it in items]
            rejs = rejs_by_profile.get(pid, [])
            c_centers: list[list[float]] = []
            c_rejs: list[list[float]] = []
            if cone is not None:
                c_vecs = []
                c_wts = []
                for it in items:
                    cv = cone.center(it["vec"])
                    if cv is not None:
                        c_vecs.append(cv)
                        c_wts.append(it["weight"])
                if c_vecs:
                    c_centers = build_profile_subcenters(c_vecs, c_wts)
                c_rejs = [cv for rv in rejs if (cv := cone.center(rv)) is not None]
            out.append(
                {
                    "id": meta["id"],
                    "name": meta["name"],
                    "is_owner": meta["is_owner"],
                    "centers": build_profile_subcenters(vecs, wts),
                    "rejections": rejs,
                    "c_centers": c_centers,
                    "c_rejections": c_rejs,
                    "cone": cone,
                }
            )
        return out

    def match_embedding(
        self,
        embedding: list[float],
        *,
        threshold: float = DEFAULT_LOCK_THRESHOLD,
        margin: float = DEFAULT_LOCK_MARGIN,
        negative_margin: float = DEFAULT_NEGATIVE_MARGIN,
        prototypes: list[dict[str, Any]] | None = None,
    ) -> dict[str, Any]:
        """Matches a single 192-d speaker embedding against all enrolled voice profiles."""
        q = _l2_normalize(embedding)
        protos = prototypes if prototypes is not None else self._load_profile_prototypes()
        if not protos:
            return {"matched": False, "profile_id": None, "name": None, "is_owner": False, "score": 0.0, "margin": 0.0}

        cone: VoiceprintCone | None = protos[0].get("cone") if protos else None
        if cone is not None and all(p.get("c_centers") for p in protos):
            q_centered = cone.center(q)
            if q_centered is not None:
                c_scored: list[tuple[float, float, dict[str, Any], float, float]] = []
                for prof in protos:
                    raw_sim = max(cosine(q, c) for c in prof["centers"])
                    raw_neg = max((cosine(q, r) for r in prof.get("rejections") or []), default=-1.0)
                    c_sim = max(cosine(q_centered, c) for c in prof["c_centers"])
                    c_neg = max((cosine(q_centered, r) for r in prof.get("c_rejections") or []), default=-1.0)
                    c_scored.append((c_sim, raw_sim, prof, c_neg, raw_neg))
                c_scored.sort(key=lambda item: item[0], reverse=True)
                top_c, top_raw, top_prof, top_c_neg, top_raw_neg = c_scored[0]
                second_c = c_scored[1][0] if len(c_scored) > 1 else 0.0
                top_c_margin = top_c - second_c
                c_threshold = max(0.34, threshold - 0.16)
                raw_floor = max(0.39, threshold - 0.14)
                if top_c < c_threshold or top_raw < raw_floor:
                    return {
                        "matched": False,
                        "profile_id": None,
                        "name": None,
                        "is_owner": False,
                        "score": round(top_raw, 4),
                        "margin": round(top_c_margin, 4),
                        "centered_score": round(top_c, 4),
                        "reason": "below_threshold",
                    }
                if len(c_scored) > 1:
                    best_other_raw = max(item[1] for item in c_scored[1:])
                    if top_c_margin < margin or (top_raw - best_other_raw) < 0.01:
                        return {
                            "matched": False,
                            "profile_id": None,
                            "name": None,
                            "is_owner": False,
                            "score": round(top_raw, 4),
                            "margin": round(top_c_margin, 4),
                            "centered_score": round(top_c, 4),
                            "reason": "ambiguous_margin",
                        }
                c_neg_margin = max(0.08, negative_margin)
                if (top_raw_neg > -0.5 and (top_raw - top_raw_neg) < negative_margin) or (
                    top_c_neg > -0.5 and (top_c - top_c_neg) < c_neg_margin
                ):
                    return {
                        "matched": False,
                        "profile_id": None,
                        "name": None,
                        "is_owner": False,
                        "score": round(top_raw, 4),
                        "margin": round(top_c_margin, 4),
                        "centered_score": round(top_c, 4),
                        "reason": "negative_rejection_veto",
                    }
                return {
                    "matched": True,
                    "profile_id": top_prof["id"],
                    "name": top_prof["name"],
                    "is_owner": top_prof["is_owner"],
                    "score": round(top_raw, 4),
                    "margin": round(top_c_margin, 4),
                    "centered_score": round(top_c, 4),
                    "reason": "locked_cone",
                }

        scored: list[tuple[float, dict[str, Any], float]] = []
        for prof in protos:
            best_sim = max(cosine(q, c) for c in prof["centers"])
            max_neg = max((cosine(q, r) for r in prof.get("rejections") or []), default=-1.0)
            scored.append((best_sim, prof, max_neg))
        scored.sort(key=lambda item: item[0], reverse=True)

        top_score, top_prof, top_neg = scored[0]
        second_score = scored[1][0] if len(scored) > 1 else 0.0
        top_margin = top_score - second_score

        if top_score < threshold:
            return {
                "matched": False,
                "profile_id": None,
                "name": None,
                "is_owner": False,
                "score": round(top_score, 4),
                "margin": round(top_margin, 4),
                "reason": "below_threshold",
            }
        if len(scored) > 1 and top_margin < margin:
            return {
                "matched": False,
                "profile_id": None,
                "name": None,
                "is_owner": False,
                "score": round(top_score, 4),
                "margin": round(top_margin, 4),
                "reason": "ambiguous_margin",
            }
        if top_neg > -0.5 and (top_score - top_neg) < negative_margin:
            return {
                "matched": False,
                "profile_id": None,
                "name": None,
                "is_owner": False,
                "score": round(top_score, 4),
                "margin": round(top_margin, 4),
                "reason": "negative_rejection_veto",
            }
        return {
            "matched": True,
            "profile_id": top_prof["id"],
            "name": top_prof["name"],
            "is_owner": top_prof["is_owner"],
            "score": round(top_score, 4),
            "margin": round(top_margin, 4),
            "reason": "locked",
        }

    def resolve_window_speakers(
        self,
        source_id: str,
        window_id: str,
        speaker_embeddings: list[dict[str, Any]],
        *,
        threshold: float = DEFAULT_LOCK_THRESHOLD,
        margin: float = DEFAULT_LOCK_MARGIN,
    ) -> dict[str, dict[str, Any]]:
        """Resolves each local MOSS speaker tag (`S01`, `S02`...) to either:
          - An enrolled `voice_profile` (with `cannot-link` one-to-one conflict prevention in the same window)
          - An existing anonymous cluster in the same `source_id` (`Speaker A`, `Speaker B`...)
          - Or a new anonymous speaker label (`说话人 1`, `说话人 2`...)
        Returns mapping: raw_tag -> {cluster_key, label, is_owner, profile_id, score, margin, embedding, clean_seconds, snr_db}
        """
        protos = self._load_profile_prototypes()
        existing_clusters = self.db.execute(
            "SELECT * FROM session_speaker_clusters WHERE source_id=?", (source_id,)
        ).fetchall()

        existing_anon: list[tuple[str, str, list[float]]] = []
        used_anon_nums: set[int] = set()
        for row in existing_clusters:
            nm = str(row["matched_name"] or "")
            m = re.fullmatch(r"说话人\s*(\d+)", nm)
            if m:
                used_anon_nums.add(int(m.group(1)))
            if not row["matched_profile_id"]:
                vec = unpack_embedding(row["embedding"])
                if vec and nm:
                    existing_anon.append((row["cluster_key"], nm, vec))

        # Score all tags against enrolled profiles first; apply one-to-one cannot-link within the window
        tag_matches: dict[str, dict[str, Any]] = {}
        candidates: list[tuple[float, str, dict[str, Any], dict[str, Any]]] = []
        for item in speaker_embeddings:
            tag = str(item["speaker_tag"])
            emb = item.get("embedding")
            if emb and len(emb) == EMBEDDING_DIM:
                res = self.match_embedding(emb, threshold=threshold, margin=margin, prototypes=protos)
                if res["matched"]:
                    candidates.append((res["score"], tag, res, item))

        # Greedy best-score assignment per bisection half ("" vs "B2_") ensures two distinct MOSS
        # speakers in the same pass don't both lock to the same person, while allowing B2_S01 in the
        # second half of a bisected clip to lock to the same person as S01 in the first half.
        def _half_key(tag: str) -> str:
            idx = tag.rfind("_")
            return tag[:idx] if tag.startswith("B") and idx > 0 else "B1"

        candidates.sort(key=lambda x: x[0], reverse=True)
        claimed_profiles_by_half: dict[str, set[str]] = {}
        for score, tag, res, item in candidates:
            pid = res["profile_id"]
            half = _half_key(tag)
            claimed = claimed_profiles_by_half.setdefault(half, set())
            if pid in claimed:
                continue
            claimed.add(pid)
            tag_matches[tag] = {
                "cluster_key": f"{window_id}:{tag}",
                "label": res["name"],
                "is_owner": bool(res["is_owner"]),
                "profile_id": pid,
                "score": res["score"],
                "margin": res["margin"],
                "centered_score": res.get("centered_score"),
                "match_reason": res.get("reason"),
                "embedding": item.get("embedding"),
                "clean_seconds": float(item.get("clean_seconds") or 0.0),
                "snr_db": float(item.get("snr_db") or 0.0),
                "sample_start_sec": float(item.get("sample_start_sec") or 0.0),
                "sample_end_sec": float(item.get("sample_end_sec") or 0.0),
            }

        # Resolve unmatched tags against same-session anonymous clusters (and earlier bisection halves)
        claimed_anon_by_half: dict[str, set[str]] = {}
        ordered_unmatched = sorted(
            [item for item in speaker_embeddings if str(item["speaker_tag"]) not in tag_matches],
            key=lambda it: (0 if _half_key(str(it["speaker_tag"])) == "B1" else 1, str(it["speaker_tag"])),
        )
        for item in ordered_unmatched:
            tag = str(item["speaker_tag"])
            half = _half_key(tag)
            claimed_anon = claimed_anon_by_half.setdefault(half, set())
            emb = item.get("embedding")
            matched_label = None
            matched_score = None
            if emb and len(emb) == EMBEDDING_DIM and existing_anon:
                q = _l2_normalize(emb)
                best_sim = -1.0
                best_lbl = None
                for _, lbl, vec in existing_anon:
                    if lbl in claimed_anon:
                        continue
                    sim = cosine(q, vec)
                    if sim > best_sim:
                        best_sim = sim
                        best_lbl = lbl
                if best_lbl and best_sim >= DEFAULT_SESSION_MERGE_THRESHOLD:
                    matched_label = best_lbl
                    matched_score = round(best_sim, 4)
                    claimed_anon.add(best_lbl)

            if not matched_label:
                next_num = 1
                while next_num in used_anon_nums:
                    next_num += 1
                used_anon_nums.add(next_num)
                matched_label = f"说话人 {next_num}"
                claimed_anon.add(matched_label)

            if emb and len(emb) == EMBEDDING_DIM:
                existing_anon.append((f"{window_id}:{tag}", matched_label, _l2_normalize(emb)))

            tag_matches[tag] = {
                "cluster_key": f"{window_id}:{tag}",
                "label": matched_label,
                "is_owner": False,
                "profile_id": None,
                "score": matched_score,
                "margin": None,
                "embedding": emb if (emb and len(emb) == EMBEDDING_DIM) else None,
                "clean_seconds": float(item.get("clean_seconds") or 0.0),
                "snr_db": float(item.get("snr_db") or 0.0),
                "sample_start_sec": float(item.get("sample_start_sec") or 0.0),
                "sample_end_sec": float(item.get("sample_end_sec") or 0.0),
            }
        return tag_matches

    def record_window_clusters(
        self,
        source_id: str,
        window_id: str,
        resolved: dict[str, dict[str, Any]],
        tag_span_ids: dict[str, list[str]],
    ) -> None:
        now = time.time()
        for tag, info in resolved.items():
            blob = pack_embedding(info["embedding"]) if info.get("embedding") else None
            spans = tag_span_ids.get(tag, [])
            self.db.execute(
                """
                INSERT INTO session_speaker_clusters(
                    source_id, cluster_key, window_id, raw_speaker_tag, embedding,
                    clean_seconds, snr_db, sample_start_sec, sample_end_sec,
                    matched_profile_id, matched_name, match_score, match_margin,
                    locked_by_user, span_ids, updated_at
                ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,0,?,?)
                ON CONFLICT(source_id, cluster_key) DO UPDATE SET
                    embedding=COALESCE(excluded.embedding, embedding),
                    clean_seconds=excluded.clean_seconds,
                    snr_db=excluded.snr_db,
                    matched_profile_id=excluded.matched_profile_id,
                    matched_name=excluded.matched_name,
                    match_score=excluded.match_score,
                    match_margin=excluded.match_margin,
                    span_ids=excluded.span_ids,
                    updated_at=excluded.updated_at
                """,
                (
                    source_id,
                    info["cluster_key"],
                    window_id,
                    tag,
                    blob,
                    info["clean_seconds"],
                    info["snr_db"],
                    info["sample_start_sec"],
                    info["sample_end_sec"],
                    info["profile_id"],
                    info["label"],
                    info["score"],
                    info["margin"],
                    json.dumps(spans, ensure_ascii=False),
                    now,
                ),
            )

    def maybe_auto_adapt_from_window(
        self,
        source_id: str,
        resolved: dict[str, dict[str, Any]],
        tag_span_ids: dict[str, list[str]],
        *,
        source_device: str = "watch",
        threshold: float = DEFAULT_LOCK_THRESHOLD,
        margin: float = DEFAULT_LOCK_MARGIN,
        enabled: bool = True,
    ) -> list[dict[str, Any]]:
        """Gated online voiceprint adaptation: absorbs high-confidence, high-SNR, acoustically
        novel embeddings (`source_kind='auto_adapt'`) with per-source rate limiting and a bounded
        rolling cap so profiles adapt across mics/rooms without drifting or overwriting anchors.

        Caller holds `self.store.write()` (or runs standalone inside its own write transaction).
        """
        if not enabled or not resolved:
            return []
        min_score = max(AUTO_ADAPT_MIN_SCORE, float(threshold) + 0.12)
        min_margin = max(AUTO_ADAPT_MIN_MARGIN, float(margin) + 0.04)
        adapted: list[dict[str, Any]] = []
        now = time.time()

        def _run() -> None:
            for tag, info in resolved.items():
                pid = info.get("profile_id")
                emb = info.get("embedding")
                if not pid or not emb or len(emb) != EMBEDDING_DIM:
                    continue
                score = info.get("score")
                match_margin = info.get("margin")
                match_reason = info.get("match_reason")
                centered_score = info.get("centered_score")
                clean_sec = float(info.get("clean_seconds") or 0.0)
                snr_db = float(info.get("snr_db") or 0.0)
                if score is None or float(score) < min_score:
                    continue
                if match_margin is None or float(match_margin) < min_margin:
                    continue
                if match_reason == "locked_cone":
                    # Under a shared reverberation cone, raw scores are inflated across all speakers;
                    # require strong cone-centered confidence and margin before auto-adapting.
                    if centered_score is None or float(centered_score) < 0.50 or float(match_margin) < max(0.14, float(margin) + 0.06):
                        continue
                if clean_sec < AUTO_ADAPT_MIN_CLEAN_SECONDS or snr_db < AUTO_ADAPT_MIN_SNR_DB:
                    continue

                # Limit to at most one auto_adapt sample per (profile, recording) to prevent a
                # single long meeting from crowding out other acoustic channels.
                already_from_source = self.db.execute(
                    """
                    SELECT 1 FROM voice_embeddings
                    WHERE profile_id=? AND source_kind='auto_adapt' AND origin_source_id=?
                    LIMIT 1
                    """,
                    (pid, source_id),
                ).fetchone()
                if already_from_source:
                    continue

                q = _l2_normalize(emb)
                # Guard against negative rejections for this profile.
                rej_rows = self.db.execute(
                    "SELECT embedding FROM voice_rejections WHERE profile_id=?", (pid,)
                ).fetchall()
                max_neg = -1.0
                for rrow in rej_rows:
                    rv = unpack_embedding(rrow["embedding"])
                    if rv is not None:
                        max_neg = max(max_neg, cosine(q, rv))
                if max_neg >= AUTO_ADAPT_MAX_NEG_SIM or (max_neg > -0.5 and (float(score) - max_neg) < AUTO_ADAPT_MIN_NEG_GAP):
                    continue

                # Require genuine acoustic novelty (< 0.93 against all existing embeddings) so we
                # capture new room/mic conditions rather than redundant near-duplicates.
                existing_rows = self.db.execute(
                    "SELECT embedding FROM voice_embeddings WHERE profile_id=?", (pid,)
                ).fetchall()
                if not existing_rows:
                    continue
                max_existing = -1.0
                for erow in existing_rows:
                    ev = unpack_embedding(erow["embedding"])
                    if ev is not None:
                        max_existing = max(max_existing, cosine(q, ev))
                if max_existing >= AUTO_ADAPT_MAX_DUP_SIM:
                    continue

                spans = tag_span_ids.get(tag) or []
                sample_id = str(uuid.uuid4())
                blob = pack_embedding(q)
                self.db.execute(
                    """
                    INSERT INTO voice_embeddings(
                        id, profile_id, source_kind, source_device, embedding, dim,
                        clean_seconds, snr_db, origin_source_id, origin_span_id, created_at
                    ) VALUES(?,?,?,?,?,?,?,?,?,?,?)
                    """,
                    (
                        sample_id,
                        pid,
                        "auto_adapt",
                        str(source_device or "mac"),
                        blob,
                        EMBEDDING_DIM,
                        clean_sec,
                        snr_db,
                        source_id,
                        (spans[0] if spans else None),
                        now,
                    ),
                )
                # Enforce rolling cap ONLY on auto_adapt samples; never prune manual enrollments or binds.
                self.db.execute(
                    """
                    DELETE FROM voice_embeddings
                    WHERE id IN (
                        SELECT id FROM voice_embeddings
                        WHERE profile_id = ?
                          AND source_kind = 'auto_adapt'
                        ORDER BY created_at DESC, clean_seconds DESC
                        LIMIT -1 OFFSET ?
                    )
                    """,
                    (pid, AUTO_ADAPT_MAX_SAMPLES),
                )
                self.db.execute("UPDATE voice_profiles SET updated_at=? WHERE id=?", (now, pid))
                adapted.append(
                    {
                        "sample_id": sample_id,
                        "profile_id": pid,
                        "clean_seconds": round(clean_sec, 2),
                        "snr_db": round(snr_db, 1),
                        "score": round(float(score), 4),
                    }
                )

        if self.db.in_transaction:
            _run()
        else:
            with self.store.write():
                _run()
                if adapted:
                    self.store.advance()
        return adapted

    # ------------------------------------------------------------------
    # Click-to-Lock (Separating `assign` vs `enroll_voiceprint`), Reject, Global Rematch
    # ------------------------------------------------------------------

    def bind_transcript_speaker(
        self,
        *,
        source_id: str,
        span_ids: list[str] | None = None,
        cluster_key: str | None = None,
        profile_id: str | None = None,
        target_name: str | None = None,
        is_owner: bool = False,
        enroll_voiceprint: bool = False,
        rematch_history: bool = True,
        async_rematch: bool = False,
        scope: str = "cluster",
        reason: str = "User voiceprint binding",
    ) -> dict[str, Any]:
        """Handles click-to-lock from Mac or iPhone transcript UI.

        Explicitly separates:
          - `enroll_voiceprint=False` (`assign`): updates labels for the selected spans/cluster only.
          - `enroll_voiceprint=True`: also adds the cluster's cached 192-d ReDimNet2+ vector to the
            person's `voice_embeddings` and optionally triggers `<100ms` global historical rematch.
        """
        # Resolve or create target profile if enrolling or profile_id given
        profile = None
        if profile_id:
            profile = self.get_profile(profile_id)
            if not profile:
                raise ValueError(f"Voice profile not found: {profile_id}")
        elif enroll_voiceprint or target_name:
            profile = self.find_profile_by_name(target_name or ("我" if is_owner else ""), is_owner=is_owner)
            if profile is None and enroll_voiceprint:
                profile = self.create_or_update_profile(
                    name=target_name or ("我" if is_owner else ""),
                    is_owner=is_owner,
                )

        resolved_name = profile["name"] if profile else ("我" if is_owner else str(target_name or "").strip())
        resolved_is_owner = profile["is_owner"] if profile else bool(is_owner)
        if not resolved_name:
            raise ValueError("Provide either profile_id or target_name")

        # Locate matching cluster row(s)
        target_clusters = self._find_clusters_for_selection(source_id, span_ids=span_ids, cluster_key=cluster_key)
        all_span_ids = list(span_ids or [])
        if scope == "cluster" and target_clusters:
            seen = {s.lower() for s in all_span_ids}
            for c in target_clusters:
                for sid in json.loads(c["span_ids"] or "[]"):
                    if sid.lower() not in seen:
                        all_span_ids.append(sid)
                        seen.add(sid.lower())

        # Clear any prior negative speaker exclusions for the bound target name so re-binding works.
        if all_span_ids:
            bound_set = {s.lower() for s in all_span_ids}
            with self.store.write():
                for erow in self.db.execute(
                    "SELECT id, speaker, span_ids FROM speaker_exclusions WHERE source_id=?",
                    (source_id,),
                ).fetchall():
                    if erow["speaker"].casefold() != resolved_name.casefold():
                        continue
                    rem = [s for s in json.loads(erow["span_ids"] or "[]") if s.lower() not in bound_set]
                    if not rem:
                        self.db.execute("DELETE FROM speaker_exclusions WHERE id=?", (erow["id"],))
                    elif len(rem) < len(json.loads(erow["span_ids"] or "[]")):
                        self.db.execute(
                            "UPDATE speaker_exclusions SET span_ids=? WHERE id=?",
                            (json.dumps(sorted(rem), separators=(",", ":")), erow["id"]),
                        )

        # Relabel source spans directly in ContextStore (authoritative on Mac)
        relabel_res = self.store._relabel_speakers(
            source_id,
            resolved_name,
            is_owner=resolved_is_owner,
            span_ids=all_span_ids or None,
            scope=scope,
            reason=reason,
            enqueue_phone_sync=False,
        )

        # Only lock/enroll the cluster's 192-d vector when scope == "cluster";
        # single-sentence corrections (`scope == "selection"`) must never poison a cluster's voiceprint.
        enrolled_samples = 0
        now = time.time()
        if scope == "cluster":
            # Also include sibling clusters in the same recording sharing the same speaker label
            extra_names = {c["matched_name"] for c in target_clusters if c["matched_name"]}
            cluster_map = {c["cluster_key"]: c for c in target_clusters}
            if extra_names:
                for sib in self.db.execute(
                    "SELECT * FROM session_speaker_clusters WHERE source_id=?",
                    (source_id,),
                ).fetchall():
                    if sib["matched_name"] in extra_names and sib["cluster_key"] not in cluster_map:
                        cluster_map[sib["cluster_key"]] = sib
            clusters_to_update = list(cluster_map.values())

            with self.store.write():
                for c in clusters_to_update:
                    self.db.execute(
                        """
                        UPDATE session_speaker_clusters
                        SET matched_profile_id=?, matched_name=?, locked_by_user=1, updated_at=?
                        WHERE source_id=? AND cluster_key=?
                        """,
                        (profile["id"] if profile else None, resolved_name, now, source_id, c["cluster_key"]),
                    )
                if enroll_voiceprint and profile:
                    # Pick up to 3 diverse, highest-quality clusters from this bind instead of
                    # inserting dozens of near-identical embeddings from one long recording.
                    candidates = []
                    for c in clusters_to_update:
                        clean_sec = float(c["clean_seconds"] or 0.0)
                        if clean_sec < 1.2:
                            continue
                        vec = unpack_embedding(c["embedding"])
                        if vec:
                            candidates.append((clean_sec, float(c["snr_db"] or 0.0), c, vec))
                    candidates.sort(key=lambda item: (item[0], item[1]), reverse=True)
                    enrolled_vecs: list[list[float]] = []
                    for clean_sec, snr_db, c, vec in candidates:
                        if enrolled_samples >= 3:
                            break
                        if any(cosine(vec, prev) >= 0.96 for prev in enrolled_vecs):
                            continue
                        sid = str(uuid.uuid4())
                        self.db.execute(
                            """
                            INSERT INTO voice_embeddings(
                                id, profile_id, source_kind, source_device, embedding, dim,
                                clean_seconds, snr_db, origin_source_id, origin_span_id, created_at
                            ) VALUES(?,?,?,?,?,?,?,?,?,?,?)
                            """,
                            (
                                sid,
                                profile["id"],
                                "transcript_bind",
                                "mac",
                                c["embedding"],
                                EMBEDDING_DIM,
                                clean_sec,
                                snr_db,
                                source_id,
                                (all_span_ids[0] if all_span_ids else None),
                                now,
                            ),
                        )
                        enrolled_vecs.append(vec)
                        enrolled_samples += 1
                    # Keep clip-less auto-bind embeddings bounded (top 24 newest/cleanest) so
                    # subcenter clustering and profile payloads stay fast over months of use.
                    if enrolled_samples > 0:
                        self.db.execute(
                            """
                            DELETE FROM voice_embeddings
                            WHERE id IN (
                                SELECT id FROM voice_embeddings
                                WHERE profile_id = ?
                                  AND source_kind = 'transcript_bind'
                                  AND (clip_relative_path IS NULL OR clip_relative_path = '')
                                ORDER BY created_at DESC, clean_seconds DESC
                                LIMIT -1 OFFSET 24
                            )
                            """,
                            (profile["id"],),
                        )
                if enrolled_samples > 0 and profile:
                    self.db.execute("UPDATE voice_profiles SET updated_at=? WHERE id=?", (now, profile["id"]))
                self.store.advance()

        self.store.refresh_mac_source_speakers([source_id])

        rematch_summary = None
        should_rematch = bool(enroll_voiceprint and rematch_history and enrolled_samples > 0)
        if should_rematch and not async_rematch:
            rematch_summary = self.rematch_history(profile_ids=[profile["id"]] if profile else None)

        return {
            "success": True,
            "source_id": source_id,
            "profile_id": profile["id"] if profile else None,
            "target_name": resolved_name,
            "is_owner": resolved_is_owner,
            "enrolled_voiceprint": enroll_voiceprint and enrolled_samples > 0,
            "enrolled_samples": enrolled_samples,
            "updated_span_count": relabel_res.get("updated_span_count", 0),
            "rematch": rematch_summary,
            "rematch_scheduled": bool(should_rematch and async_rematch),
        }

    def reject_speaker_match(
        self,
        *,
        source_id: str,
        profile_id: str | None = None,
        speaker_name: str | None = None,
        span_ids: list[str] | None = None,
        cluster_key: str | None = None,
        reason: str = "User rejected speaker match",
    ) -> dict[str, Any]:
        """Marks a speaker assignment as wrong ("这不是 XXX"), saves a negative embedding sample,
        and strips the wrong label from the matched cluster/spans without requiring re-transcription."""
        profile = self.get_profile(profile_id) if profile_id else self.find_profile_by_name(speaker_name or "")
        clusters = self._find_clusters_for_selection(source_id, span_ids=span_ids, cluster_key=cluster_key)

        target_span_ids = list(span_ids or [])
        if clusters:
            seen_sids = {s.lower() for s in target_span_ids}
            for c in clusters:
                for sid in json.loads(c["span_ids"] or "[]"):
                    if sid.lower() not in seen_sids:
                        target_span_ids.append(sid)
                        seen_sids.add(sid.lower())

        rejected_vectors = 0
        now = time.time()
        with self.store.write():
            for c in clusters:
                if profile and c["embedding"]:
                    self.db.execute(
                        """
                        INSERT INTO voice_rejections(id, profile_id, embedding, source_id, cluster_key, reason, created_at)
                        VALUES(?,?,?,?,?,?,?)
                        """,
                        (str(uuid.uuid4()), profile["id"], c["embedding"], source_id, c["cluster_key"], reason, now),
                    )
                    rejected_vectors += 1
                self.db.execute(
                    """
                    UPDATE session_speaker_clusters
                    SET matched_profile_id=NULL, matched_name='说话人', match_score=NULL, match_margin=NULL,
                        locked_by_user=0, updated_at=?
                    WHERE source_id=? AND cluster_key=?
                    """,
                    (now, source_id, c["cluster_key"]),
                )
            # Roll back any auto-adapted or auto-claimed sample originating from this rejected recording.
            if profile:
                self.db.execute(
                    """
                    DELETE FROM voice_embeddings
                    WHERE profile_id=? AND source_kind IN ('auto_adapt', 'auto_claim') AND origin_source_id=?
                    """,
                    (profile["id"], source_id),
                )
            for sid in target_span_ids:
                self.db.execute(
                    "DELETE FROM span_speaker_overrides WHERE source_id=? AND span_id=?",
                    (source_id, sid.lower()),
                )
            self.store.advance()

        excl_name = (profile["name"] if profile else str(speaker_name or "").strip())
        if excl_name and target_span_ids:
            self.store.exclude_speaker(excl_name, source_id=source_id, span_ids=target_span_ids)
        self.store.refresh_mac_source_speakers([source_id])

        return {
            "success": True,
            "profile_id": profile["id"] if profile else None,
            "speaker": excl_name,
            "rejected_vectors": rejected_vectors,
            "affected_spans": len(target_span_ids),
        }

    def _configured_thresholds(self) -> tuple[float, float]:
        thr = DEFAULT_LOCK_THRESHOLD
        margin = DEFAULT_LOCK_MARGIN
        try:
            for row in self.db.execute(
                "SELECT key, value FROM speech_settings WHERE key IN ('speaker_lock_threshold', 'speaker_lock_margin')"
            ):
                val = float(json.loads(row["value"]))
                if row["key"] == "speaker_lock_threshold":
                    thr = val
                elif row["key"] == "speaker_lock_margin":
                    margin = val
        except Exception:
            pass
        return thr, margin

    def rematch_history(
        self,
        *,
        profile_ids: list[str] | None = None,
        threshold: float | None = None,
        margin: float | None = None,
    ) -> dict[str, Any]:
        """Re-matches all unlocked historical speaker clusters across all recordings using cached
        192-d ReDimNet2+ vectors — ZERO audio re-decoding or CoreML re-inference (<100ms)."""
        t0 = time.perf_counter()
        cfg_thr, cfg_margin = self._configured_thresholds()
        eff_thr = cfg_thr if threshold is None else float(threshold)
        eff_margin = cfg_margin if margin is None else float(margin)
        protos = self._load_profile_prototypes()
        allowed_pids = set(profile_ids) if profile_ids else None

        rows = self.db.execute(
            """
            SELECT source_id, window_id, raw_speaker_tag, cluster_key, embedding,
                   matched_profile_id, matched_name, locked_by_user, span_ids
            FROM session_speaker_clusters
            WHERE embedding IS NOT NULL AND locked_by_user = 0
            """
        ).fetchall()

        # Pre-seed cannot-link per (source_id, window_id, half) with already user-locked profiles
        def _half(tag: str) -> str:
            idx = tag.rfind("_")
            return tag[:idx] if tag.startswith("B") and idx > 0 else "B1"

        claimed_by_window: dict[tuple[str, str, str], set[str]] = {}
        for lrow in self.db.execute(
            "SELECT source_id, window_id, raw_speaker_tag, matched_profile_id FROM session_speaker_clusters WHERE locked_by_user = 1 AND matched_profile_id IS NOT NULL"
        ):
            wk = (lrow["source_id"], lrow["window_id"], _half(str(lrow["raw_speaker_tag"] or "")))
            claimed_by_window.setdefault(wk, set()).add(lrow["matched_profile_id"])

        scored: list[tuple[float, sqlite3.Row, dict[str, Any]]] = []
        for row in rows:
            vec = unpack_embedding(row["embedding"])
            if not vec:
                continue
            res = self.match_embedding(vec, threshold=eff_thr, margin=eff_margin, prototypes=protos)
            if not res["matched"]:
                continue
            scored.append((res["score"], row, res))
        scored.sort(key=lambda x: x[0], reverse=True)

        updated_clusters = 0
        updated_spans = 0
        touched_sources: set[str] = set()
        now = time.time()

        with self.store.write():
            for _, row, res in scored:
                wk = (row["source_id"], row["window_id"], _half(str(row["raw_speaker_tag"] or "")))
                claimed = claimed_by_window.setdefault(wk, set())
                pid = res["profile_id"]
                if pid in claimed:
                    continue
                claimed.add(pid)
                if allowed_pids is not None and pid not in allowed_pids:
                    continue
                if row["matched_profile_id"] == pid and row["matched_name"] == res["name"]:
                    continue

                self.db.execute(
                    """
                    UPDATE session_speaker_clusters
                    SET matched_profile_id=?, matched_name=?, match_score=?, match_margin=?, updated_at=?
                    WHERE source_id=? AND cluster_key=?
                    """,
                    (
                        pid,
                        res["name"],
                        res["score"],
                        res["margin"],
                        now,
                        row["source_id"],
                        row["cluster_key"],
                    ),
                )
                updated_clusters += 1
                span_ids = json.loads(row["span_ids"] or "[]")
                for sid in span_ids:
                    updated_spans += self.db.execute(
                        """
                        INSERT INTO span_speaker_overrides(source_id, span_id, speaker, is_owner, reason, updated_at)
                        VALUES(?,?,?,?,?,?)
                        ON CONFLICT(source_id, span_id) DO UPDATE SET
                            speaker=excluded.speaker, is_owner=excluded.is_owner,
                            reason=excluded.reason, updated_at=excluded.updated_at
                        """,
                        (
                            row["source_id"],
                            str(sid).lower(),
                            res["name"],
                            int(bool(res["is_owner"])),
                            f"Voiceprint rematch ({res['score']:.2f})",
                            now,
                        ),
                    ).rowcount
                touched_sources.add(row["source_id"])
            if updated_clusters > 0:
                self.store.advance()

        if touched_sources:
            self.store.refresh_mac_source_speakers(touched_sources)

        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        return {
            "scanned_clusters": len(rows),
            "updated_clusters": updated_clusters,
            "updated_spans": updated_spans,
            "touched_sources": sorted(touched_sources),
            "elapsed_ms": round(elapsed_ms, 2),
        }

    # ------------------------------------------------------------------
    # Cross-Recording Recurring Unclaimed Guests (Aggregate, Preview, Claim, Dismiss)
    # ------------------------------------------------------------------

    @staticmethod
    def _local_day_key(ts: float, tz_offset: int | None) -> str:
        if tz_offset is not None:
            tz = _dt.timezone(_dt.timedelta(seconds=int(tz_offset)))
            return _dt.datetime.fromtimestamp(float(ts), tz=tz).date().isoformat()
        return _dt.datetime.fromtimestamp(float(ts)).astimezone().date().isoformat()

    def _try_link_profile_memory_file(self, profile_name: str) -> None:
        """Links a newly created/claimed non-owner profile to an existing `people/*.md` note if present."""
        clean = str(profile_name or "").strip()
        if not clean or clean == "我":
            return
        try:
            import memory_review

            people_dir = self.data_dir / "memories" / "people"
            if not people_dir.is_dir():
                return
            target_key = _norm_person_key(clean)
            for md in sorted(people_dir.glob("*.md")):
                rel = f"people/{md.name}"
                try:
                    text = md.read_text(encoding="utf-8", errors="ignore")
                except OSError:
                    continue
                first_line = next((ln.lstrip("#").strip() for ln in text.splitlines() if ln.strip().startswith("#")), "")
                stem_key = _norm_person_key(md.stem)
                head_key = _norm_person_key(re.split(r"[·•\-—–:：|（(]", first_line, maxsplit=1)[0]) if first_line else ""
                if target_key in (stem_key, head_key) or (len(clean) == 3 and _norm_person_key(clean[1:]) in (stem_key, head_key)):
                    memory_review.auto_link_voiceprint_memory_file(self.store, rel, title=first_line, content=text)
                    return
        except Exception:
            return

    def _try_save_cluster_preview_clip(
        self,
        profile_id: str,
        sample_id: str,
        source_id: str,
        span_ids: list[str],
    ) -> str | None:
        """Fail-open extraction of a compact playable AAC clip (<=6s) for a claimed/auto-claimed sample."""
        try:
            from audio_playback_clip import playback_clip

            srow = self.db.execute("SELECT payload FROM sources WHERE id=? AND deleted=0", (source_id,)).fetchone()
            if not srow:
                return None
            payload = json.loads(srow["payload"])
            wanted = {str(s).lower() for s in (span_ids or []) if str(s).strip()}
            spans = [
                sp for sp in (payload.get("spans") or [])
                if isinstance(sp, dict) and str(sp.get("id") or "").lower() in wanted and sp.get("chunk_id")
            ]
            if not spans:
                return None
            spans.sort(
                key=lambda sp: (
                    1 if 2.0 <= max(0.0, float(sp.get("end_at") or 0.0) - float(sp.get("recorded_at") or 0.0)) <= 7.0 else 0,
                    max(0.0, float(sp.get("end_at") or 0.0) - float(sp.get("recorded_at") or 0.0)),
                ),
                reverse=True,
            )
            for sp in spans[:3]:
                cid = str(sp.get("chunk_id") or "")
                crow = self.db.execute(
                    "SELECT recorded_at, duration_sec, relative_path FROM audio_chunks WHERE chunk_id=?",
                    (cid,),
                ).fetchone()
                if not crow or not crow["relative_path"]:
                    continue
                audio_path = (self.store.directory / crow["relative_path"]).resolve()
                if not audio_path.is_file():
                    continue
                c_rec = float(crow["recorded_at"] or 0.0)
                c_dur = float(crow["duration_sec"] or 0.0)
                sp_start = float(sp.get("recorded_at") or 0.0)
                sp_end = float(sp.get("end_at") or (sp_start + 2.5))
                offset_s = max(0.0, sp_start - c_rec)
                clip_dur = min(GUEST_MAX_PREVIEW_SECONDS, max(1.2, sp_end - sp_start), max(0.0, c_dur - offset_s))
                if clip_dur < 1.0:
                    continue
                start_us = int(round(offset_s * 1_000_000))
                end_us = min(int(round(c_dur * 1_000_000)), int(round((offset_s + clip_dur) * 1_000_000)))
                if end_us <= start_us:
                    continue
                clip_bytes = playback_clip(audio_path, start_us, end_us)
                if not clip_bytes:
                    continue
                pdir = self.clips_dir / profile_id
                pdir.mkdir(parents=True, exist_ok=True)
                dest = pdir / f"{sample_id}.m4a"
                dest.write_bytes(clip_bytes)
                return str(dest.relative_to(self.store.directory))
        except Exception:
            return None
        return None

    def list_unclaimed_guests(
        self,
        *,
        limit: int = 8,
        min_recordings: int = 2,
        min_single_recording_clean_seconds: float = 18.0,
        lookback_days: int = GUEST_DEFAULT_LOOKBACK_DAYS,
    ) -> list[dict[str, Any]]:
        """Aggregates recurring unmatched speaker clusters across recordings into claimable guests.

        Uses single-connection batched SQLite queries (zero N+1), applies cannot-link within each
        window, guards against grey-zone known-speaker splitting and already-labeled spans, and
        attaches a playable audio clip and verbatim transcript excerpt from the cleanest span.
        """
        cutoff = time.time() - max(1, int(lookback_days)) * 86400.0
        cluster_rows = self.db.execute(
            """
            SELECT source_id, cluster_key, window_id, raw_speaker_tag, embedding,
                   clean_seconds, snr_db, sample_start_sec, sample_end_sec, span_ids, updated_at
            FROM session_speaker_clusters
            WHERE matched_profile_id IS NULL
              AND locked_by_user = 0
              AND embedding IS NOT NULL
              AND clean_seconds >= ?
              AND updated_at >= ?
            ORDER BY updated_at DESC
            LIMIT 600
            """,
            (GUEST_MIN_CLEAN_SECONDS, cutoff),
        ).fetchall()
        if not cluster_rows:
            return []

        source_ids = sorted({str(r["source_id"]) for r in cluster_rows})
        source_placeholders = ",".join("?" for _ in source_ids)
        sources_by_id: dict[str, dict[str, Any]] = {}
        chunk_ids_needed: set[str] = set()
        for srow in self.db.execute(
            f"SELECT id, payload FROM sources WHERE deleted=0 AND id IN ({source_placeholders})",
            source_ids,
        ).fetchall():
            try:
                payload = json.loads(srow["payload"])
            except Exception:
                continue
            sid_key = str(srow["id"])
            raw_spans = payload.get("spans") or []
            try:
                effective_spans = self.store._apply_speaker_overrides(sid_key, raw_spans)
            except Exception:
                effective_spans = raw_spans
            spans_by_id: dict[str, dict[str, Any]] = {}
            for sp in effective_spans:
                if not isinstance(sp, dict) or not sp.get("id"):
                    continue
                spans_by_id[str(sp["id"]).lower()] = sp
                cid = sp.get("chunk_id")
                if cid:
                    chunk_ids_needed.add(str(cid))
            sources_by_id[sid_key] = {
                "title": str(payload.get("title") or "").strip(),
                "recorded_at": float(payload.get("recorded_at") or 0.0),
                "timezone_offset": payload.get("timezone_offset"),
                "spans_by_id": spans_by_id,
            }
        if not sources_by_id:
            return []

        chunks_by_id: dict[str, dict[str, Any]] = {}
        if chunk_ids_needed:
            try:
                chunk_list = sorted(chunk_ids_needed)
                chunk_placeholders = ",".join("?" for _ in chunk_list)
                for crow in self.db.execute(
                    f"SELECT chunk_id, recorded_at, duration_sec, relative_path FROM audio_chunks WHERE chunk_id IN ({chunk_placeholders})",
                    chunk_list,
                ).fetchall():
                    rel = str(crow["relative_path"] or "")
                    abs_path = (self.store.directory / rel) if rel else None
                    chunks_by_id[str(crow["chunk_id"])] = {
                        "chunk_id": str(crow["chunk_id"]),
                        "recorded_at": float(crow["recorded_at"] or 0.0),
                        "duration_sec": float(crow["duration_sec"] or 0.0),
                        "exists": bool(abs_path and abs_path.is_file()),
                    }
            except sqlite3.OperationalError:
                pass

        dismissals: list[list[float]] = []
        for drow in self.db.execute("SELECT embedding FROM voice_guest_dismissals").fetchall():
            dv = unpack_embedding(drow["embedding"])
            if dv is not None:
                dismissals.append(dv)

        protos = self._load_profile_prototypes()
        eff_thr, eff_margin = self._configured_thresholds()
        grey_zone_guard = max(0.45, eff_thr - 0.04)

        # Prepare valid candidate clusters, filtering out dismissed voices, labeled spans, and known-speaker fragments.
        candidates: list[dict[str, Any]] = []
        for r in cluster_rows:
            src_id = str(r["source_id"])
            src_info = sources_by_id.get(src_id)
            if not src_info:
                continue
            vec = unpack_embedding(r["embedding"])
            if vec is None:
                continue
            if dismissals and max(cosine(vec, dv) for dv in dismissals) >= GUEST_DISMISS_THRESHOLD:
                continue

            span_ids = [str(s).lower() for s in json.loads(r["span_ids"] or "[]") if str(s).strip()]
            matched_spans = [src_info["spans_by_id"][sid] for sid in span_ids if sid in src_info["spans_by_id"]]
            if not matched_spans:
                continue
            if all(sp.get("speaker_attribution_excluded") for sp in matched_spans):
                continue
            # Skip clusters whose spans were already given an explicit non-anonymous name (e.g. selection override).
            explicit_named = sum(
                1 for sp in matched_spans
                if (lbl := classify_transcript_span(sp)[0]) and not is_anonymous_speaker_label(lbl)
            )
            if explicit_named * 2 >= len(matched_spans):
                continue

            known_near = False
            if protos:
                mres = self.match_embedding(vec, threshold=eff_thr, margin=eff_margin, prototypes=protos)
                if mres["matched"]:
                    continue
                if mres.get("reason") != "negative_rejection_veto" and float(mres.get("score") or 0.0) >= grey_zone_guard:
                    known_near = True

            times = [float(sp["recorded_at"]) for sp in matched_spans if sp.get("recorded_at")]
            ts = max(times) if times else (src_info["recorded_at"] or float(r["updated_at"]))
            tz_off = next(
                (sp.get("timezone_offset") for sp in matched_spans if sp.get("timezone_offset") is not None),
                src_info["timezone_offset"],
            )
            candidates.append(
                {
                    "source_id": src_id,
                    "cluster_key": str(r["cluster_key"]),
                    "window_key": (src_id, str(r["window_id"] or ""), _cluster_half_key(r["raw_speaker_tag"])),
                    "vec": _l2_normalize(vec),
                    "clean_seconds": float(r["clean_seconds"] or 0.0),
                    "snr_db": float(r["snr_db"] or 0.0),
                    "span_ids": [str(sp["id"]) for sp in matched_spans],
                    "spans": matched_spans,
                    "timestamp": ts,
                    "day_key": self._local_day_key(ts, tz_off),
                    "known_near": known_near,
                    "updated_at": float(r["updated_at"]),
                }
            )
        if not candidates:
            return []

        # Greedy spherical clustering (cleanest first) with strict intra-window cannot-link.
        candidates.sort(key=lambda c: (c["clean_seconds"], c["snr_db"], c["timestamp"]), reverse=True)
        groups: list[dict[str, Any]] = []
        for cand in candidates:
            best_group = None
            best_sim = -1.0
            for grp in groups:
                if cand["window_key"] in grp["window_keys"]:
                    continue
                sim = cosine(cand["vec"], grp["centroid"])
                if sim >= GUEST_CLUSTER_THRESHOLD and sim > best_sim:
                    best_sim = sim
                    best_group = grp
            if best_group is not None:
                best_group["items"].append(cand)
                best_group["window_keys"].add(cand["window_key"])
                wts = [max(0.5, min(6.0, it["clean_seconds"])) for it in best_group["items"]]
                best_group["centroid"] = _weighted_unit_mean(
                    [it["vec"] for it in best_group["items"]], wts
                ) or best_group["centroid"]
            elif not cand["known_near"]:
                groups.append(
                    {
                        "items": [cand],
                        "window_keys": {cand["window_key"]},
                        "centroid": cand["vec"],
                    }
                )

        guests: list[dict[str, Any]] = []
        for grp in groups:
            centroid = grp["centroid"]
            if dismissals and max(cosine(centroid, dv) for dv in dismissals) >= GUEST_DISMISS_THRESHOLD:
                continue
            if protos:
                mres = self.match_embedding(centroid, threshold=eff_thr, margin=eff_margin, prototypes=protos)
                if mres["matched"]:
                    continue

            items = grp["items"]
            rec_ids = sorted({it["source_id"] for it in items})
            day_keys = sorted({it["day_key"] for it in items})
            total_clean = sum(it["clean_seconds"] for it in items)
            total_spans = sum(len(it["span_ids"]) for it in items)
            qualifies = (len(rec_ids) >= min_recordings and total_clean >= 4.0) or (
                total_clean >= min_single_recording_clean_seconds and total_spans >= 3
            )
            if not qualifies:
                continue

            # Pick the best playable preview span & verbatim excerpt across the guest's clusters.
            best_preview: dict[str, Any] | None = None
            best_excerpt = ""
            best_preview_rank: tuple[int, float, float] = (-1, -1.0, -1.0)
            rep_item = max(items, key=lambda it: (it["clean_seconds"], it["snr_db"], it["timestamp"]))
            for it in sorted(items, key=lambda x: (x["clean_seconds"], x["snr_db"]), reverse=True):
                for sp in it["spans"]:
                    _, _, body = classify_transcript_span(sp)
                    clean_body = " ".join(body.split()).strip()
                    if not best_excerpt and len(clean_body) >= 4:
                        best_excerpt = clean_body[:48] + ("…" if len(clean_body) > 48 else "")
                    cid = str(sp.get("chunk_id") or "")
                    cmeta = chunks_by_id.get(cid)
                    if not cmeta or not cmeta["exists"] or cmeta["duration_sec"] <= 0.5:
                        continue
                    sp_start = float(sp.get("recorded_at") or 0.0)
                    sp_end = float(sp.get("end_at") or (sp_start + 2.5))
                    dur = max(0.0, sp_end - sp_start)
                    offset_s = max(0.0, sp_start - cmeta["recorded_at"])
                    avail = max(0.0, cmeta["duration_sec"] - offset_s)
                    clip_dur = min(GUEST_MAX_PREVIEW_SECONDS, max(1.2, dur), avail)
                    if clip_dur < 1.0:
                        continue
                    # Prefer spans in the sweet spot (2.5s..6.0s) with readable text.
                    in_sweet_spot = 1 if 2.0 <= dur <= 7.0 else 0
                    has_text = 1 if len(clean_body) >= 4 else 0
                    rank = (in_sweet_spot * 2 + has_text, clip_dur, it["snr_db"])
                    if rank > best_preview_rank:
                        best_preview_rank = rank
                        start_us = int(round(offset_s * 1_000_000))
                        end_us = int(round((offset_s + clip_dur) * 1_000_000))
                        max_us = int(round(cmeta["duration_sec"] * 1_000_000))
                        end_us = min(max_us, max(start_us + 1_000_000, end_us))
                        if end_us > start_us:
                            best_preview = {
                                "chunk_id": cid,
                                "start_us": start_us,
                                "end_us": end_us,
                                "duration_sec": round((end_us - start_us) / 1_000_000.0, 2),
                            }
                            if clean_body:
                                best_excerpt = clean_body[:48] + ("…" if len(clean_body) > 48 else "")

            stable_seed = f"{rep_item['source_id']}|{rep_item['cluster_key']}"
            guest_id = "guest_" + hashlib.sha256(stable_seed.encode("utf-8")).hexdigest()[:16]
            guests.append(
                {
                    "id": guest_id,
                    "recording_count": len(rec_ids),
                    "day_count": len(day_keys),
                    "cluster_count": len(items),
                    "span_count": total_spans,
                    "total_clean_seconds": round(total_clean, 2),
                    "last_seen_at": round(max(it["timestamp"] for it in items), 3),
                    "sample_excerpt": best_excerpt,
                    "representative_source_id": rep_item["source_id"],
                    "representative_cluster_key": rep_item["cluster_key"],
                    "preview_clip": best_preview,
                    "clusters": [
                        {
                            "source_id": it["source_id"],
                            "cluster_key": it["cluster_key"],
                            "span_ids": it["span_ids"],
                        }
                        for it in items
                    ],
                }
            )

        guests.sort(
            key=lambda g: (
                g["day_count"] >= 2,
                g["recording_count"],
                g["total_clean_seconds"],
                g["last_seen_at"],
            ),
            reverse=True,
        )
        return guests[: max(1, int(limit))]

    def claim_unclaimed_guest(
        self,
        *,
        clusters: list[dict[str, Any]],
        profile_id: str | None = None,
        target_name: str | None = None,
        is_owner: bool = False,
        enroll_voiceprint: bool = True,
        rematch_history: bool = True,
        async_rematch: bool = False,
        reason: str = "User claimed recurring voice",
    ) -> dict[str, Any]:
        """Claims a cross-recording unclaimed guest group into a new or existing voice profile.

        Binds all clusters atomically across recordings, enrolls up to 3 diverse cleanest embeddings,
        bumps every touched recording revision via `refresh_mac_source_speakers`, and optionally
        runs global historical rematch to sweep any remaining short fragments.
        """
        if not isinstance(clusters, list) or not clusters:
            raise ValueError("clusters must be a non-empty list")

        profile = None
        if profile_id:
            profile = self.get_profile(profile_id)
            if not profile:
                raise ValueError(f"Voice profile not found: {profile_id}")
        elif enroll_voiceprint or target_name or is_owner:
            lookup_name = target_name or ("我" if is_owner else "")
            profile = self.find_profile_by_name(lookup_name, is_owner=is_owner)
            if profile is None:
                profile = self.create_or_update_profile(name=lookup_name, is_owner=is_owner)

        resolved_name = profile["name"] if profile else ("我" if is_owner else str(target_name or "").strip())
        resolved_is_owner = profile["is_owner"] if profile else bool(is_owner)
        if not resolved_name:
            raise ValueError("Provide either profile_id or target_name")

        # Load matching cluster rows across all referenced recordings.
        selected_rows: list[sqlite3.Row] = []
        seen_keys: set[tuple[str, str]] = set()
        for ref in clusters:
            if not isinstance(ref, dict):
                continue
            sid = str(ref.get("source_id") or "").strip()
            ck = str(ref.get("cluster_key") or "").strip()
            if not sid or not ck or (sid, ck) in seen_keys:
                continue
            row = self.db.execute(
                "SELECT * FROM session_speaker_clusters WHERE source_id=? AND cluster_key=?",
                (sid, ck),
            ).fetchone()
            if row:
                seen_keys.add((sid, ck))
                selected_rows.append(row)

        if not selected_rows:
            raise ValueError("No matching speaker clusters found for this guest")

        touched_sources: set[str] = set()
        updated_spans = 0
        enrolled_samples = 0
        claimed_vecs: list[list[float]] = []
        now = time.time()

        with self.store.write():
            # Include sibling anonymous clusters in the same recording sharing the same matched_name.
            expanded_rows: list[sqlite3.Row] = list(selected_rows)
            names_by_source: dict[str, set[str]] = {}
            for row in selected_rows:
                nm = str(row["matched_name"] or "").strip()
                if nm and not row["matched_profile_id"]:
                    names_by_source.setdefault(str(row["source_id"]), set()).add(nm)
            for sid, names in names_by_source.items():
                for sib in self.db.execute(
                    "SELECT * FROM session_speaker_clusters WHERE source_id=? AND matched_profile_id IS NULL",
                    (sid,),
                ).fetchall():
                    key = (sid, str(sib["cluster_key"]))
                    if key not in seen_keys and str(sib["matched_name"] or "").strip() in names:
                        seen_keys.add(key)
                        expanded_rows.append(sib)

            for row in expanded_rows:
                src_id = str(row["source_id"])
                touched_sources.add(src_id)
                span_ids = [str(s).lower() for s in json.loads(row["span_ids"] or "[]") if str(s).strip()]
                if span_ids:
                    bound_set = set(span_ids)
                    for erow in self.db.execute(
                        "SELECT id, speaker, span_ids FROM speaker_exclusions WHERE source_id=?",
                        (src_id,),
                    ).fetchall():
                        if erow["speaker"].casefold() != resolved_name.casefold():
                            continue
                        rem = [s for s in json.loads(erow["span_ids"] or "[]") if s.lower() not in bound_set]
                        if not rem:
                            self.db.execute("DELETE FROM speaker_exclusions WHERE id=?", (erow["id"],))
                        elif len(rem) < len(json.loads(erow["span_ids"] or "[]")):
                            self.db.execute(
                                "UPDATE speaker_exclusions SET span_ids=? WHERE id=?",
                                (json.dumps(sorted(rem), separators=(",", ":")), erow["id"]),
                            )
                    for spid in span_ids:
                        updated_spans += self.db.execute(
                            """
                            INSERT INTO span_speaker_overrides(source_id, span_id, speaker, is_owner, reason, updated_at)
                            VALUES(?,?,?,?,?,?)
                            ON CONFLICT(source_id, span_id) DO UPDATE SET
                                speaker=excluded.speaker, is_owner=excluded.is_owner,
                                reason=excluded.reason, updated_at=excluded.updated_at
                            """,
                            (src_id, spid, resolved_name, int(bool(resolved_is_owner)), reason, now),
                        ).rowcount
                self.db.execute(
                    """
                    UPDATE session_speaker_clusters
                    SET matched_profile_id=?, matched_name=?, locked_by_user=1, updated_at=?
                    WHERE source_id=? AND cluster_key=?
                    """,
                    (profile["id"] if profile else None, resolved_name, now, src_id, row["cluster_key"]),
                )

            if enroll_voiceprint and profile:
                emb_candidates: list[tuple[float, float, sqlite3.Row, list[float]]] = []
                for row in expanded_rows:
                    clean_sec = float(row["clean_seconds"] or 0.0)
                    if clean_sec < 1.2:
                        continue
                    vec = unpack_embedding(row["embedding"])
                    if vec:
                        emb_candidates.append((clean_sec, float(row["snr_db"] or 0.0), row, vec))
                emb_candidates.sort(key=lambda item: (item[0], item[1]), reverse=True)
                for clean_sec, snr_db, row, vec in emb_candidates:
                    if enrolled_samples >= 3:
                        break
                    if any(cosine(vec, prev) >= 0.96 for prev in claimed_vecs):
                        continue
                    spans = json.loads(row["span_ids"] or "[]")
                    sample_id = str(uuid.uuid4())
                    clip_rel = (
                        self._try_save_cluster_preview_clip(profile["id"], sample_id, str(row["source_id"]), spans)
                        if enrolled_samples == 0
                        else None
                    )
                    self.db.execute(
                        """
                        INSERT INTO voice_embeddings(
                            id, profile_id, source_kind, source_device, embedding, dim,
                            clean_seconds, snr_db, clip_relative_path, origin_source_id, origin_span_id, created_at
                        ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
                        """,
                        (
                            sample_id,
                            profile["id"],
                            "transcript_bind",
                            "mac",
                            row["embedding"],
                            EMBEDDING_DIM,
                            clean_sec,
                            snr_db,
                            clip_rel,
                            str(row["source_id"]),
                            (str(spans[0]) if spans else None),
                            now,
                        ),
                    )
                    claimed_vecs.append(vec)
                    enrolled_samples += 1

                if enrolled_samples > 0:
                    self.db.execute(
                        """
                        DELETE FROM voice_embeddings
                        WHERE id IN (
                            SELECT id FROM voice_embeddings
                            WHERE profile_id = ?
                              AND source_kind = 'transcript_bind'
                              AND (clip_relative_path IS NULL OR clip_relative_path = '')
                            ORDER BY created_at DESC, clean_seconds DESC
                            LIMIT -1 OFFSET 24
                        )
                        """,
                        (profile["id"],),
                    )
                    self.db.execute("UPDATE voice_profiles SET updated_at=? WHERE id=?", (now, profile["id"]))

            # Remove matching guest dismissals if the user explicitly claimed this voice later.
            if claimed_vecs:
                centroid = _weighted_unit_mean(claimed_vecs)
                if centroid is not None:
                    for drow in self.db.execute("SELECT id, embedding FROM voice_guest_dismissals").fetchall():
                        dv = unpack_embedding(drow["embedding"])
                        if dv is not None and cosine(centroid, dv) >= GUEST_DISMISS_THRESHOLD:
                            self.db.execute("DELETE FROM voice_guest_dismissals WHERE id=?", (drow["id"],))
            self.store.advance()

        if touched_sources:
            self.store.refresh_mac_source_speakers(touched_sources)
        if profile and not resolved_is_owner:
            self._try_link_profile_memory_file(resolved_name)

        rematch_summary = None
        should_rematch = bool(enroll_voiceprint and rematch_history and enrolled_samples > 0)
        if should_rematch and not async_rematch:
            rematch_summary = self.rematch_history(profile_ids=[profile["id"]] if profile else None)

        return {
            "success": True,
            "profile_id": profile["id"] if profile else None,
            "target_name": resolved_name,
            "is_owner": resolved_is_owner,
            "claimed_clusters": len(expanded_rows),
            "enrolled_samples": enrolled_samples,
            "updated_span_count": updated_spans,
            "touched_sources": sorted(touched_sources),
            "rematch": rematch_summary,
            "rematch_scheduled": bool(should_rematch and async_rematch),
        }

    def dismiss_unclaimed_guest(self, *, clusters: list[dict[str, Any]]) -> dict[str, Any]:
        """Marks a recurring anonymous voice group as dismissed so it no longer appears in suggestions."""
        if not isinstance(clusters, list) or not clusters:
            raise ValueError("clusters must be a non-empty list")
        vecs: list[list[float]] = []
        wts: list[float] = []
        for ref in clusters:
            if not isinstance(ref, dict):
                continue
            sid = str(ref.get("source_id") or "").strip()
            ck = str(ref.get("cluster_key") or "").strip()
            if not sid or not ck:
                continue
            row = self.db.execute(
                "SELECT embedding, clean_seconds FROM session_speaker_clusters WHERE source_id=? AND cluster_key=?",
                (sid, ck),
            ).fetchone()
            if not row:
                continue
            v = unpack_embedding(row["embedding"])
            if v is not None:
                vecs.append(v)
                wts.append(max(0.5, min(6.0, float(row["clean_seconds"] or 2.0))))
        centroid = _weighted_unit_mean(vecs, wts)
        if centroid is None:
            raise ValueError("No valid embeddings found for dismissed guest clusters")

        blob = pack_embedding(centroid)
        now = time.time()
        with self.store.write():
            existing_id = None
            for drow in self.db.execute("SELECT id, embedding FROM voice_guest_dismissals").fetchall():
                dv = unpack_embedding(drow["embedding"])
                if dv is not None and cosine(centroid, dv) >= 0.90:
                    existing_id = drow["id"]
                    break
            if existing_id:
                self.db.execute(
                    "UPDATE voice_guest_dismissals SET embedding=?, created_at=? WHERE id=?",
                    (blob, now, existing_id),
                )
                dismissal_id = existing_id
            else:
                dismissal_id = str(uuid.uuid4())
                self.db.execute(
                    "INSERT INTO voice_guest_dismissals(id, embedding, created_at) VALUES(?,?,?)",
                    (dismissal_id, blob, now),
                )
            self.store.advance()
        return {"success": True, "dismissal_id": dismissal_id}

    def auto_claim_recurring_voices(
        self,
        *,
        threshold: float | None = None,
        margin: float | None = None,
        auto_adapt_enabled: bool = True,
        auto_claim_enabled: bool = True,
        lookback_days: int = GUEST_DEFAULT_LOOKBACK_DAYS,
    ) -> dict[str, Any]:
        """Two-layer automatic speaker claiming with zero manual prompts:

        Pass 1 (Transductive Acoustic Auto-Claim):
            Clusters unmatched anonymous segments across recordings (with intra-window cannot-link).
            When a multi-cluster pooled centroid (>=2 clusters, >=4.0s clean) confidently locks onto
            an already-enrolled profile and every member cluster stays acoustically compatible with
            that profile (and unrejected), automatically attributes the whole group and absorbs at
            most one clean novel `auto_adapt` embedding.

        Pass 2 (Cross-Recording Semantic + Acoustic Consensus Auto-Claim):
            Checks pending `speaker_proposals` pointing to the same non-owner person across >=2
            distinct recordings. When their underlying unmatched 192-d clusters agree acoustically
            (>=0.60) and do not conflict with any other enrolled profile or rejection, automatically
            claims/creates the profile (`source_kind='auto_claim'`, reversible via reject/delete),
            links any matching `people/*.md` memory file, marks those proposals `auto_applied`,
            and runs historical rematch.
        """
        if not auto_claim_enabled:
            return {"acoustic_claimed_clusters": 0, "semantic_claimed_people": [], "touched_sources": []}

        cfg_thr, cfg_margin = self._configured_thresholds()
        eff_thr = cfg_thr if threshold is None else float(threshold)
        eff_margin = cfg_margin if margin is None else float(margin)
        member_floor = max(0.42, eff_thr - 0.14)
        cutoff = time.time() - max(1, int(lookback_days)) * 86400.0

        touched_sources: set[str] = set()
        acoustic_claimed_clusters = 0
        semantic_claimed_people: list[dict[str, Any]] = []
        rematch_profile_ids: set[str] = set()

        # Preload window cannot-link reservations for already-matched profiles.
        window_claimed_profiles: dict[tuple[str, str, str], set[str]] = {}
        for lrow in self.db.execute(
            """
            SELECT source_id, window_id, raw_speaker_tag, matched_profile_id
            FROM session_speaker_clusters
            WHERE matched_profile_id IS NOT NULL
            """
        ).fetchall():
            wk = (str(lrow["source_id"]), str(lrow["window_id"] or ""), _cluster_half_key(lrow["raw_speaker_tag"]))
            window_claimed_profiles.setdefault(wk, set()).add(str(lrow["matched_profile_id"]))

        # --------------------------------------------------------------
        # Pass 1: Transductive Acoustic Auto-Claim into known profiles
        # --------------------------------------------------------------
        protos = self._load_profile_prototypes()
        proto_by_id = {p["id"]: p for p in protos}
        if protos:
            unmatched_rows = self.db.execute(
                """
                SELECT c.source_id, c.cluster_key, c.window_id, c.raw_speaker_tag, c.embedding,
                       c.clean_seconds, c.snr_db, c.span_ids, c.updated_at
                FROM session_speaker_clusters c
                JOIN sources s ON s.id = c.source_id
                WHERE s.deleted = 0
                  AND c.matched_profile_id IS NULL
                  AND c.locked_by_user = 0
                  AND c.embedding IS NOT NULL
                  AND c.clean_seconds >= ?
                  AND c.updated_at >= ?
                ORDER BY c.clean_seconds DESC, c.updated_at DESC
                LIMIT 600
                """,
                (GUEST_MIN_CLEAN_SECONDS, cutoff),
            ).fetchall()

            groups: list[dict[str, Any]] = []
            for r in unmatched_rows:
                vec = unpack_embedding(r["embedding"])
                if vec is None:
                    continue
                vec = _l2_normalize(vec)
                wk = (str(r["source_id"]), str(r["window_id"] or ""), _cluster_half_key(r["raw_speaker_tag"]))
                item = {
                    "row": r,
                    "source_id": str(r["source_id"]),
                    "cluster_key": str(r["cluster_key"]),
                    "window_key": wk,
                    "vec": vec,
                    "clean_seconds": float(r["clean_seconds"] or 0.0),
                    "snr_db": float(r["snr_db"] or 0.0),
                    "span_ids": [str(s).lower() for s in json.loads(r["span_ids"] or "[]") if str(s).strip()],
                }
                best_grp = None
                best_sim = -1.0
                for grp in groups:
                    if wk in grp["window_keys"]:
                        continue
                    sim = cosine(vec, grp["centroid"])
                    if sim >= GUEST_CLUSTER_THRESHOLD and sim > best_sim:
                        best_sim = sim
                        best_grp = grp
                if best_grp is not None:
                    best_grp["items"].append(item)
                    best_grp["window_keys"].add(wk)
                    wts = [max(0.5, min(6.0, it["clean_seconds"])) for it in best_grp["items"]]
                    best_grp["centroid"] = _weighted_unit_mean([it["vec"] for it in best_grp["items"]], wts) or best_grp["centroid"]
                else:
                    groups.append({"items": [item], "window_keys": {wk}, "centroid": vec})

            now = time.time()
            for grp in groups:
                items = grp["items"]
                if len(items) < 2 or sum(it["clean_seconds"] for it in items) < 4.0:
                    continue
                mres = self.match_embedding(grp["centroid"], threshold=eff_thr, margin=eff_margin, prototypes=protos)
                if not mres["matched"]:
                    continue
                pid = str(mres["profile_id"])
                prof = proto_by_id.get(pid)
                if not prof:
                    continue
                pname = str(mres["name"])
                is_owner = bool(mres["is_owner"])
                rejs = prof.get("rejections") or []

                # Every member cluster must individually stay acoustically plausible, unrejected, and cannot-link free.
                eligible_items: list[dict[str, Any]] = []
                for it in items:
                    if pid in window_claimed_profiles.get(it["window_key"], set()):
                        continue
                    member_sim = max(cosine(it["vec"], c) for c in prof["centers"])
                    if member_sim < member_floor:
                        continue
                    max_neg = max((cosine(it["vec"], rv) for rv in rejs), default=-1.0)
                    if max_neg > -0.5 and (member_sim - max_neg) < DEFAULT_NEGATIVE_MARGIN:
                        continue
                    eligible_items.append(it)
                if len(eligible_items) < 2:
                    continue

                with self.store.write():
                    for it in eligible_items:
                        window_claimed_profiles.setdefault(it["window_key"], set()).add(pid)
                        self.db.execute(
                            """
                            UPDATE session_speaker_clusters
                            SET matched_profile_id=?, matched_name=?, match_score=?, match_margin=?, updated_at=?
                            WHERE source_id=? AND cluster_key=? AND locked_by_user=0
                            """,
                            (pid, pname, mres["score"], mres["margin"], now, it["source_id"], it["cluster_key"]),
                        )
                        for spid in it["span_ids"]:
                            self.db.execute(
                                """
                                INSERT INTO span_speaker_overrides(source_id, span_id, speaker, is_owner, reason, updated_at)
                                VALUES(?,?,?,?,?,?)
                                ON CONFLICT(source_id, span_id) DO UPDATE SET
                                    speaker=excluded.speaker, is_owner=excluded.is_owner,
                                    reason=excluded.reason, updated_at=excluded.updated_at
                                """,
                                (
                                    it["source_id"],
                                    spid,
                                    pname,
                                    int(is_owner),
                                    f"Voiceprint auto-claim ({mres['score']:.2f})",
                                    now,
                                ),
                            )
                        touched_sources.add(it["source_id"])
                        acoustic_claimed_clusters += 1

                    # Absorb at most one cleanest novel channel vector as low-weight `auto_adapt`.
                    if auto_adapt_enabled:
                        best_it = max(eligible_items, key=lambda x: (x["clean_seconds"], x["snr_db"]))
                        if best_it["clean_seconds"] >= AUTO_ADAPT_MIN_CLEAN_SECONDS and best_it["snr_db"] >= AUTO_ADAPT_MIN_SNR_DB:
                            self.maybe_auto_adapt_from_window(
                                best_it["source_id"],
                                {
                                    "AUTO": {
                                        "profile_id": pid,
                                        "embedding": best_it["vec"],
                                        "score": max(float(mres["score"]), AUTO_ADAPT_MIN_SCORE),
                                        "margin": max(float(mres["margin"]), AUTO_ADAPT_MIN_MARGIN),
                                        "centered_score": mres.get("centered_score"),
                                        "match_reason": mres.get("reason"),
                                        "clean_seconds": best_it["clean_seconds"],
                                        "snr_db": best_it["snr_db"],
                                    }
                                },
                                {"AUTO": best_it["span_ids"]},
                                source_device="auto_claim",
                                threshold=eff_thr,
                                margin=eff_margin,
                                enabled=True,
                            )
                    self.store.advance()

        # --------------------------------------------------------------
        # Pass 2: Cross-Recording Semantic + Acoustic Consensus Auto-Claim
        # --------------------------------------------------------------
        try:
            proposal_rows = self.db.execute(
                """
                SELECT id, source_id, payload
                FROM speaker_proposals
                WHERE state = 'pending'
                ORDER BY id ASC
                """
            ).fetchall()
        except sqlite3.OperationalError:
            proposal_rows = []

        if proposal_rows:
            # Refresh prototypes after Pass 1
            protos = self._load_profile_prototypes()
            by_person_key: dict[str, list[dict[str, Any]]] = {}
            for prow in proposal_rows:
                try:
                    item = json.loads(prow["payload"])
                    args = item.get("args") or {}
                except Exception:
                    continue
                target_name = str(args.get("target_speaker") or "").strip()
                is_owner = bool(args.get("is_owner", False))
                if is_owner or _is_anonymous_or_generic_name(target_name):
                    continue
                src_id = str(prow["source_id"] or "").strip()
                span_ids = {str(s).lower() for s in (args.get("span_ids") or []) if str(s).strip()}
                if not src_id or not span_ids:
                    continue
                # Ensure recording exists and isn't deleted or memory-excluded.
                if not self.db.execute("SELECT 1 FROM sources WHERE id=? AND deleted=0", (src_id,)).fetchone():
                    continue
                if self.db.execute("SELECT 1 FROM memory_exclusions WHERE source_id=?", (src_id,)).fetchone():
                    continue
                # Skip if user explicitly rejected this name on these spans.
                excluded = False
                for erow in self.db.execute(
                    "SELECT speaker, span_ids FROM speaker_exclusions WHERE source_id=?", (src_id,)
                ).fetchall():
                    if _norm_person_key(erow["speaker"]) == _norm_person_key(target_name):
                        excl_spans = {str(s).lower() for s in json.loads(erow["span_ids"] or "[]")}
                        if excl_spans & span_ids:
                            excluded = True
                            break
                if excluded:
                    continue

                # Locate unmatched cluster(s) carrying these spans with a usable 192-d vector.
                matched_clusters = []
                for crow in self.db.execute(
                    """
                    SELECT * FROM session_speaker_clusters
                    WHERE source_id=? AND matched_profile_id IS NULL AND locked_by_user=0
                      AND embedding IS NOT NULL AND clean_seconds >= 1.2
                    """,
                    (src_id,),
                ).fetchall():
                    c_spans = {str(s).lower() for s in json.loads(crow["span_ids"] or "[]")}
                    if c_spans & span_ids:
                        vec = unpack_embedding(crow["embedding"])
                        if vec is not None:
                            matched_clusters.append((crow, _l2_normalize(vec)))
                if not matched_clusters:
                    continue
                best_crow, best_vec = max(
                    matched_clusters,
                    key=lambda pair: (float(pair[0]["clean_seconds"] or 0.0), float(pair[0]["snr_db"] or 0.0)),
                )
                pkey = _norm_person_key(target_name)
                by_person_key.setdefault(pkey, []).append(
                    {
                        "proposal_id": int(prow["id"]),
                        "target_name": target_name,
                        "source_id": src_id,
                        "cluster_row": best_crow,
                        "cluster_key": str(best_crow["cluster_key"]),
                        "window_key": (src_id, str(best_crow["window_id"] or ""), _cluster_half_key(best_crow["raw_speaker_tag"])),
                        "vec": best_vec,
                        "clean_seconds": float(best_crow["clean_seconds"] or 0.0),
                        "snr_db": float(best_crow["snr_db"] or 0.0),
                        "span_ids": [str(s).lower() for s in json.loads(best_crow["span_ids"] or "[]") if str(s).strip()],
                    }
                )

            # Evaluate each candidate person with >=2 distinct recordings.
            now = time.time()
            for pkey, entries in by_person_key.items():
                # Deduplicate to cleanest entry per source_id
                by_src: dict[str, dict[str, Any]] = {}
                for ent in entries:
                    prev = by_src.get(ent["source_id"])
                    if prev is None or (ent["clean_seconds"], ent["snr_db"]) > (prev["clean_seconds"], prev["snr_db"]):
                        by_src[ent["source_id"]] = ent
                if len(by_src) < 2:
                    continue

                # Find the strongest acoustically consistent clique (>=2 distinct sources, >=0.60 cosine).
                src_entries = sorted(by_src.values(), key=lambda e: (e["clean_seconds"], e["snr_db"]), reverse=True)
                best_clique: list[dict[str, Any]] = []
                for seed in src_entries:
                    clique = [seed]
                    for other in src_entries:
                        if other["source_id"] == seed["source_id"]:
                            continue
                        if all(cosine(other["vec"], c["vec"]) >= GUEST_CLUSTER_THRESHOLD for c in clique):
                            clique.append(other)
                    if len(clique) > len(best_clique):
                        best_clique = clique
                if len(best_clique) < 2:
                    continue

                wts = [max(0.5, min(6.0, e["clean_seconds"])) for e in best_clique]
                centroid = _weighted_unit_mean([e["vec"] for e in best_clique], wts)
                if centroid is None:
                    continue
                if min(cosine(e["vec"], centroid) for e in best_clique) < GUEST_CLUSTER_THRESHOLD:
                    continue

                canonical_name = best_clique[0]["target_name"]
                # Guard: never auto-claim if this voice matches a DIFFERENT enrolled person!
                if protos:
                    conflict = self.match_embedding(centroid, threshold=eff_thr, margin=eff_margin, prototypes=protos)
                    if conflict["matched"] and _norm_person_key(conflict["name"]) != pkey:
                        continue
                    # Also guard if strongly aligned to another person's rejections/profile when creating a new person.
                    existing_same = self.find_profile_by_name(canonical_name, is_owner=False)
                    if existing_same:
                        rej_rows = self.db.execute(
                            "SELECT embedding FROM voice_rejections WHERE profile_id=?", (existing_same["id"],)
                        ).fetchall()
                        if any(
                            (rv := unpack_embedding(rr["embedding"])) is not None and cosine(centroid, rv) >= 0.55
                            for rr in rej_rows
                        ):
                            continue
                else:
                    existing_same = self.find_profile_by_name(canonical_name, is_owner=False)

                profile = existing_same or self.create_or_update_profile(name=canonical_name, is_owner=False)
                pid = str(profile["id"])
                pname = str(profile["name"])

                # Guard against intra-window cannot-link conflict with already-locked same profile.
                clique_ok = [e for e in best_clique if pid not in window_claimed_profiles.get(e["window_key"], set())]
                if len(clique_ok) < 2:
                    continue

                enrolled = 0
                enrolled_vecs: list[list[float]] = []
                proposal_ids_applied = {e["proposal_id"] for e in entries if e["source_id"] in {x["source_id"] for x in clique_ok}}
                with self.store.write():
                    for ent in clique_ok:
                        window_claimed_profiles.setdefault(ent["window_key"], set()).add(pid)
                        self.db.execute(
                            """
                            UPDATE session_speaker_clusters
                            SET matched_profile_id=?, matched_name=?, match_score=?, match_margin=?, updated_at=?
                            WHERE source_id=? AND cluster_key=? AND locked_by_user=0
                            """,
                            (pid, pname, round(cosine(ent["vec"], centroid), 4), None, now, ent["source_id"], ent["cluster_key"]),
                        )
                        for spid in ent["span_ids"]:
                            self.db.execute(
                                """
                                INSERT INTO span_speaker_overrides(source_id, span_id, speaker, is_owner, reason, updated_at)
                                VALUES(?,?,?,?,?,?)
                                ON CONFLICT(source_id, span_id) DO UPDATE SET
                                    speaker=excluded.speaker, is_owner=excluded.is_owner,
                                    reason=excluded.reason, updated_at=excluded.updated_at
                                """,
                                (ent["source_id"], spid, pname, 0, "Cross-recording semantic + acoustic auto-claim", now),
                            )
                        touched_sources.add(ent["source_id"])

                        if enrolled < 3 and not any(cosine(ent["vec"], prev) >= 0.96 for prev in enrolled_vecs):
                            sample_id = str(uuid.uuid4())
                            clip_rel = (
                                self._try_save_cluster_preview_clip(pid, sample_id, ent["source_id"], ent["span_ids"])
                                if enrolled == 0
                                else None
                            )
                            self.db.execute(
                                """
                                INSERT INTO voice_embeddings(
                                    id, profile_id, source_kind, source_device, embedding, dim,
                                    clean_seconds, snr_db, clip_relative_path, origin_source_id, origin_span_id, created_at
                                ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
                                """,
                                (
                                    sample_id,
                                    pid,
                                    "auto_claim",
                                    "auto_claim",
                                    pack_embedding(ent["vec"]),
                                    EMBEDDING_DIM,
                                    ent["clean_seconds"],
                                    ent["snr_db"],
                                    clip_rel,
                                    ent["source_id"],
                                    (ent["span_ids"][0] if ent["span_ids"] else None),
                                    now,
                                ),
                            )
                            enrolled_vecs.append(ent["vec"])
                            enrolled += 1

                    # Mark consensus proposals as auto_applied so chat never redundantly asks the user.
                    auto_result = json.dumps(
                        {
                            "success": True,
                            "changed": True,
                            "state": "auto_applied",
                            "profile_id": pid,
                            "target_speaker": pname,
                            "enrolled_samples": enrolled,
                        },
                        ensure_ascii=False,
                    )
                    for prop_id in sorted(proposal_ids_applied):
                        self.db.execute(
                            "UPDATE speaker_proposals SET state='auto_applied', result=? WHERE id=? AND state='pending'",
                            (auto_result, prop_id),
                        )
                    self.db.execute("UPDATE voice_profiles SET updated_at=? WHERE id=?", (now, pid))
                    self.store.advance()

                self._try_link_profile_memory_file(pname)
                rematch_profile_ids.add(pid)
                semantic_claimed_people.append(
                    {
                        "profile_id": pid,
                        "name": pname,
                        "sources": sorted({e["source_id"] for e in clique_ok}),
                        "enrolled_samples": enrolled,
                    }
                )
                protos = self._load_profile_prototypes()

        if touched_sources:
            self.store.refresh_mac_source_speakers(touched_sources)

        if rematch_profile_ids:
            rematch = self.rematch_history(
                profile_ids=sorted(rematch_profile_ids),
                threshold=eff_thr,
                margin=eff_margin,
            )
            touched_sources.update(rematch.get("touched_sources") or [])

        return {
            "acoustic_claimed_clusters": acoustic_claimed_clusters,
            "semantic_claimed_people": semantic_claimed_people,
            "touched_sources": sorted(touched_sources),
        }

    def has_acoustic_cross_day_recurrence(
        self,
        source_id: str,
        span_ids: list[str],
        existing_days: set[_dt.date],
    ) -> bool:
        """Checks whether an anonymous cluster's voiceprint recurs acoustically on another day."""
        return has_acoustic_cross_day_recurrence_readonly(self.db, source_id, span_ids, existing_days)

    # ------------------------------------------------------------------
    # Dynamic MOSS Hotwords Builder (Voiceprints + Memory)
    # ------------------------------------------------------------------

    def build_hotwords(self, custom_hotwords: list[str] | None = None, limit: int = 32) -> list[str]:
        terms: list[str] = []
        seen: set[str] = set()

        def _add(val: str) -> None:
            s = str(val or "").strip()
            if not s or len(s) > 40 or s in ("我", "说话人"):
                return
            key = s.casefold()
            if key not in seen:
                seen.add(key)
                terms.append(s)

        for hw in custom_hotwords or []:
            _add(hw)

        for r in self.db.execute("SELECT name, aliases FROM voice_profiles ORDER BY is_owner DESC, updated_at DESC"):
            _add(r["name"])
            for alias in json.loads(r["aliases"] or "[]"):
                _add(alias)

        # Pull recent person/project titles from Mac memory directory if present
        memory_root = self.data_dir / "memory"
        for subdir in ("people", "projects"):
            d = memory_root / subdir
            if not d.is_dir():
                continue
            files = sorted(d.glob("*.md"), key=lambda p: p.stat().st_mtime, reverse=True)[:12]
            for f in files:
                try:
                    first_line = f.read_text(encoding="utf-8", errors="ignore").splitlines()[0]
                    title = first_line.lstrip("#").strip()
                    if title:
                        _add(title)
                except Exception:
                    pass
            if len(terms) >= limit:
                break
        return terms[:limit]

    # ------------------------------------------------------------------
    # Internal Helpers
    # ------------------------------------------------------------------

    def _find_clusters_for_selection(
        self,
        source_id: str,
        *,
        span_ids: list[str] | None = None,
        cluster_key: str | None = None,
    ) -> list[sqlite3.Row]:
        if cluster_key:
            row = self.db.execute(
                "SELECT * FROM session_speaker_clusters WHERE source_id=? AND cluster_key=?",
                (source_id, cluster_key),
            ).fetchone()
            return [row] if row else []
        wanted = {str(s).lower() for s in (span_ids or []) if str(s).strip()}
        if not wanted:
            return []
        rows = self.db.execute(
            "SELECT * FROM session_speaker_clusters WHERE source_id=?", (source_id,)
        ).fetchall()
        matched = []
        for r in rows:
            c_spans = {str(s).lower() for s in json.loads(r["span_ids"] or "[]")}
            if c_spans & wanted:
                matched.append(r)
        return matched

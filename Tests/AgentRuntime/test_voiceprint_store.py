"""Unit & integration tests for Mac VoiceprintStore enhancements:
  1. Shared-channel cone centering (`VoiceprintCone`) for far-field / reverberant rooms
  2. Cross-person chimera sample sanitization (`sanitize_profile_samples`)
  3. Gated online voiceprint auto-adaptation (`maybe_auto_adapt_from_window`) + reject rollback
  4. Cross-recording recurring unclaimed guests (`list_unclaimed_guests`, `claim_unclaimed_guest`, `dismiss_unclaimed_guest`)
  5. Acoustic cross-day recurrence feeding `speaker_proposals._worth_asking`
  6. HTTP endpoints (`/v1/voiceprints/profiles?include_guests=1`, `/v1/voiceprints/guests*`) & `rtc_transport.permitted_route`
  7. SQLite `EXPLAIN QUERY PLAN` verifying indexed unmatched cluster lookups
"""
from __future__ import annotations

import datetime as dt
import hashlib
import json
import math
import socket
import sys
import tempfile
import time
import unittest
import urllib.request
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Apps/MacApp/Context"))
sys.path.insert(0, str(ROOT / "Apps/MacApp/Access"))

from context_server import ContextService
from context_store import ContextStore
from mac_audio_pipeline import MacAudioPipeline
from rtc_transport import permitted_route
import speaker_proposals
from voiceprint_store import (
    AUTO_ADAPT_MAX_SAMPLES,
    EMBEDDING_DIM,
    VoiceprintStore,
    cosine,
    pack_embedding,
)


def _norm(vec: list[float]) -> list[float]:
    n = math.sqrt(sum(x * x for x in vec))
    return [x / n for x in vec]


def _basis(idx: int, value: float = 1.0) -> list[float]:
    v = [0.0] * EMBEDDING_DIM
    v[idx] = value
    return _norm(v)


def _mix(*pairs: tuple[list[float], float]) -> list[float]:
    acc = [0.0] * EMBEDDING_DIM
    for vec, w in pairs:
        for i in range(EMBEDDING_DIM):
            acc[i] += vec[i] * w
    return _norm(acc)


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def _seed_mac_source_with_cluster(
    store: ContextStore,
    vp: VoiceprintStore,
    pipeline: MacAudioPipeline,
    *,
    source_id: str,
    window_id: str,
    cluster_key: str,
    raw_tag: str,
    speaker_label: str,
    embedding: list[float],
    recorded_at: float,
    clean_seconds: float = 4.5,
    snr_db: float = 18.0,
    span_texts: list[str] | None = None,
    create_audio_file: bool = True,
    chunk_id: str | None = None,
    matched_profile_id: str | None = None,
) -> tuple[str, list[str], str]:
    texts = span_texts or ["我们明天上午十点同步一下进度。"]
    cid = chunk_id or str(uuid.uuid4())
    rel_audio = f"audio/test/{cid}.m4a"
    if create_audio_file:
        abs_audio = store.directory / rel_audio
        abs_audio.parent.mkdir(parents=True, exist_ok=True)
        abs_audio.write_bytes(b"fake-m4a-bytes")

    spans = []
    span_ids = []
    t = recorded_at + 2.0
    for text in texts:
        spid = str(uuid.uuid4())
        span_ids.append(spid)
        spans.append(
            {
                "id": spid,
                "chunk_id": cid,
                "recorded_at": round(t, 3),
                "end_at": round(t + 3.2, 3),
                "text": f"[{speaker_label}] {text}",
                "speaker": speaker_label,
                "is_owner": False,
                "cluster_key": cluster_key,
                "timezone_offset": 28800,
            }
        )
        t += 4.0

    row = store.db.execute("SELECT payload, version FROM sources WHERE id=?", (source_id,)).fetchone()
    if row:
        payload = json.loads(row["payload"])
        payload["version"] = int(row["version"]) + 1
        payload["spans"] = list(payload.get("spans") or []) + spans
        payload["end_at"] = max(float(payload.get("end_at") or recorded_at), t)
    else:
        lib_id, sess_id = source_id.split("/", 1)
        dev_id = str(uuid.uuid4())
        payload = {
            "library_id": lib_id,
            "session_id": sess_id,
            "device_id": dev_id,
            "generation": 1,
            "version": 1,
            "deleted": False,
            "recorded_at": recorded_at,
            "end_at": t,
            "timezone_offset": 28800,
            "transcribed_on_mac": True,
            "spans": spans,
        }
    payload["text_sha256"] = hashlib.sha256(
        "\n".join(str(s["text"]) for s in payload["spans"]).encode("utf-8")
    ).hexdigest()
    store.sync_source(payload)

    now = time.time()
    with store.write():
        if create_audio_file:
            store.db.execute(
                """
                INSERT OR IGNORE INTO audio_chunks(
                    chunk_id, library_id, session_id, source_id, device_id, chunk_seq,
                    recorded_at, duration_sec, timezone_offset, source_kind, codec, sample_rate,
                    sha256, byte_size, relative_path, vad_status, speech_seconds, vad_intervals,
                    transcription_status, window_id, created_at, updated_at
                ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """,
                (
                    cid,
                    payload["library_id"],
                    payload["session_id"],
                    source_id,
                    payload["device_id"],
                    0,
                    recorded_at,
                    60.0,
                    28800,
                    "watch",
                    "aac",
                    16000,
                    "0" * 64,
                    14,
                    rel_audio,
                    "speech",
                    clean_seconds,
                    "[]",
                    "done",
                    window_id,
                    now,
                    now,
                ),
            )
        store.db.execute(
            """
            INSERT INTO session_speaker_clusters(
                source_id, cluster_key, window_id, raw_speaker_tag, embedding,
                clean_seconds, snr_db, sample_start_sec, sample_end_sec,
                matched_profile_id, matched_name, match_score, match_margin,
                locked_by_user, span_ids, updated_at
            ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,0,?,?)
            """,
            (
                source_id,
                cluster_key,
                window_id,
                raw_tag,
                pack_embedding(embedding),
                clean_seconds,
                snr_db,
                2.0,
                5.2,
                matched_profile_id,
                speaker_label,
                None,
                None,
                json.dumps(span_ids),
                now,
            ),
        )
    return source_id, span_ids, cid


class VoiceprintStoreEnhancementTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="momo-vp-test-")
        self.data_dir = Path(self._tmp.name)
        self.store = ContextStore(self.data_dir / "context")
        self.pipeline = MacAudioPipeline(self.store, data_dir=self.data_dir)
        self.vp = self.pipeline.voiceprints

    def tearDown(self) -> None:
        self.store.close()
        self._tmp.cleanup()

    def test_shared_channel_cone_separates_far_field_speakers(self) -> None:
        # Three speakers sharing a tight reverberant room channel cone:
        # Raw pairwise cosine is ~0.92, squeezing raw margins below 0.08.
        channel = _basis(0)
        v_a = _mix((channel, 0.96), (_basis(1), 0.28))
        v_b = _mix((channel, 0.96), (_basis(2), 0.28))
        v_c = _mix((channel, 0.96), (_basis(3), 0.28))
        self.assertGreater(cosine(v_a, v_b), 0.90)

        pa = self.vp.create_or_update_profile(name="Alice")
        pb = self.vp.create_or_update_profile(name="Bob")
        pc = self.vp.create_or_update_profile(name="Carol")
        self.vp.add_sample(pa["id"], v_a, clean_seconds=4.0)
        self.vp.add_sample(pb["id"], v_b, clean_seconds=4.0)
        self.vp.add_sample(pc["id"], v_c, clean_seconds=4.0)

        # Query slightly noisier version of Alice in the same room cone:
        # Raw diff to Bob is < 0.08 (raw matcher alone would fail margin), yet cone-centered margin locks Alice.
        query_a = _mix((channel, 0.96), (_basis(1), 0.22), (_basis(4), 0.17))
        raw_a = cosine(query_a, v_a)
        raw_b = cosine(query_a, v_b)
        self.assertLess(raw_a - raw_b, 0.08)

        res = self.vp.match_embedding(query_a)
        self.assertTrue(res["matched"], res)
        self.assertEqual(res["profile_id"], pa["id"])
        self.assertEqual(res["reason"], "locked_cone")

        # Pure orthogonal noise far outside the channel cone must still fail raw floor.
        noise = _basis(50)
        noise_res = self.vp.match_embedding(noise)
        self.assertFalse(noise_res["matched"])
        self.assertEqual(noise_res["reason"], "below_threshold")

    def test_cross_person_chimera_sample_sanitization(self) -> None:
        v_a = _basis(10)
        v_b = _basis(20)
        pa = self.vp.create_or_update_profile(name="Alice")
        pb = self.vp.create_or_update_profile(name="Bob")

        # Alice has 3 clean anchors plus 1 contaminated transcript_bind carrying Bob's voice.
        self.vp.add_sample(pa["id"], _mix((v_a, 0.98), (_basis(11), 0.15)), source_kind="enrollment", clean_seconds=4.0)
        self.vp.add_sample(pa["id"], _mix((v_a, 0.97), (_basis(12), 0.18)), source_kind="enrollment", clean_seconds=4.0)
        self.vp.add_sample(pa["id"], _mix((v_a, 0.96), (_basis(13), 0.20)), source_kind="transcript_bind", clean_seconds=3.0)
        self.vp.add_sample(pa["id"], _mix((v_b, 0.96), (_basis(21), 0.20)), source_kind="transcript_bind", clean_seconds=3.0)

        self.vp.add_sample(pb["id"], _mix((v_b, 0.98), (_basis(22), 0.15)), source_kind="enrollment", clean_seconds=4.0)
        self.vp.add_sample(pb["id"], _mix((v_b, 0.97), (_basis(23), 0.18)), source_kind="enrollment", clean_seconds=4.0)

        # Querying Bob must lock cleanly to Bob, NOT fail margin due to Alice's contaminated sample.
        query_b = _mix((v_b, 0.95), (_basis(24), 0.30))
        res = self.vp.match_embedding(query_b)
        self.assertTrue(res["matched"], res)
        self.assertEqual(res["profile_id"], pb["id"])

    def test_gated_auto_adaptation_guardrails_cap_and_reject_rollback(self) -> None:
        v_owner = _basis(30)
        v_other = _basis(40)
        owner = self.vp.create_or_update_profile(name="我", is_owner=True)
        other = self.vp.create_or_update_profile(name="同事")
        self.vp.add_sample(owner["id"], v_owner, source_kind="enrollment", clean_seconds=5.0)
        self.vp.add_sample(other["id"], v_other, source_kind="enrollment", clean_seconds=5.0)

        # Novel far-field watch voice (~0.80 cosine to enrollment, well below 0.93 dup ceiling)
        v_watch = _mix((v_owner, 0.80), (_basis(31), 0.60))
        self.assertTrue(0.75 < cosine(v_watch, v_owner) < 0.85)

        def _entry(emb, *, score=0.80, margin=0.45, clean=4.2, snr=16.0):
            return {
                "S01": {
                    "profile_id": owner["id"],
                    "embedding": emb,
                    "score": score,
                    "margin": margin,
                    "clean_seconds": clean,
                    "snr_db": snr,
                }
            }

        # Guardrail rejects: disabled, low score, tight margin, short clip, low SNR, near-duplicate
        self.assertEqual(self.vp.maybe_auto_adapt_from_window("l/s0", _entry(v_watch), {}, enabled=False), [])
        self.assertEqual(self.vp.maybe_auto_adapt_from_window("l/s0", _entry(v_watch, score=0.61), {}), [])
        self.assertEqual(self.vp.maybe_auto_adapt_from_window("l/s0", _entry(v_watch, margin=0.09), {}), [])
        self.assertEqual(self.vp.maybe_auto_adapt_from_window("l/s0", _entry(v_watch, clean=2.1), {}), [])
        self.assertEqual(self.vp.maybe_auto_adapt_from_window("l/s0", _entry(v_watch, snr=6.0), {}), [])
        v_dup = _mix((v_owner, 0.99), (_basis(32), 0.10))
        self.assertEqual(self.vp.maybe_auto_adapt_from_window("l/s0", _entry(v_dup), {}), [])

        # Valid high-confidence novel clip adapts once per source_id
        adapted = self.vp.maybe_auto_adapt_from_window("l/s1", _entry(v_watch), {"S01": ["sp-1"]}, source_device="watch")
        self.assertEqual(len(adapted), 1)
        # Same source_id rate-limited to 1 sample
        v_watch2 = _mix((v_owner, 0.78), (_basis(33), 0.62))
        self.assertEqual(self.vp.maybe_auto_adapt_from_window("l/s1", _entry(v_watch2), {"S01": ["sp-2"]}), [])

        # Rolling cap of AUTO_ADAPT_MAX_SAMPLES never prunes manual enrollment
        for i in range(AUTO_ADAPT_MAX_SAMPLES + 4):
            vec = _mix((v_owner, 0.78), (_basis(60 + i), 0.62))
            self.vp.maybe_auto_adapt_from_window(f"l/cap-{i}", _entry(vec), {"S01": [f"sp-c-{i}"]})
        rows = self.store.db.execute(
            "SELECT source_kind FROM voice_embeddings WHERE profile_id=?", (owner["id"],)
        ).fetchall()
        kinds = [r["source_kind"] for r in rows]
        self.assertEqual(kinds.count("enrollment"), 1)
        self.assertEqual(kinds.count("auto_adapt"), AUTO_ADAPT_MAX_SAMPLES)

        # Rejecting the recording rolls back auto_adapt from that source_id
        src_rej = f"{uuid.uuid4()}/{uuid.uuid4()}"
        v_rej = _mix((v_owner, 0.79), (_basis(90), 0.61))
        _, sp_ids, _ = _seed_mac_source_with_cluster(
            self.store,
            self.vp,
            self.pipeline,
            source_id=src_rej,
            window_id="w-rej",
            cluster_key="w-rej:S01",
            raw_tag="S01",
            speaker_label="我",
            embedding=v_rej,
            recorded_at=time.time() - 100,
            matched_profile_id=owner["id"],
        )
        adapted_rej = self.vp.maybe_auto_adapt_from_window(src_rej, _entry(v_rej), {"S01": sp_ids})
        self.assertEqual(len(adapted_rej), 1)
        self.vp.reject_speaker_match(source_id=src_rej, profile_id=owner["id"], cluster_key="w-rej:S01")
        rem = self.store.db.execute(
            "SELECT COUNT(*) FROM voice_embeddings WHERE profile_id=? AND source_kind='auto_adapt' AND origin_source_id=?",
            (owner["id"], src_rej),
        ).fetchone()[0]
        self.assertEqual(rem, 0)

    def test_recurring_unclaimed_guests_aggregate_preview_dismiss_and_claim(self) -> None:
        # Enrolled owner to verify grey-zone known-speaker guard
        v_owner = _basis(1)
        owner = self.vp.create_or_update_profile(name="我", is_owner=True)
        self.vp.add_sample(owner["id"], v_owner, source_kind="enrollment", clean_seconds=5.0)

        # Recurring unknown colleague across 2 days + 2 recordings, plus a 3rd short fragment
        v_colleague = _basis(5)
        v_other_guest = _basis(6)
        now = time.time()
        day1 = now - 86400 * 2
        day2 = now - 3600

        src1 = f"{uuid.uuid4()}/{uuid.uuid4()}"
        src2 = f"{uuid.uuid4()}/{uuid.uuid4()}"
        src3 = f"{uuid.uuid4()}/{uuid.uuid4()}"

        _, s1_spans, s1_chunk = _seed_mac_source_with_cluster(
            self.store, self.vp, self.pipeline,
            source_id=src1, window_id="w1", cluster_key="w1:S02", raw_tag="S02",
            speaker_label="说话人 1", embedding=_mix((v_colleague, 0.96), (_basis(7), 0.20)),
            recorded_at=day1, clean_seconds=4.5, snr_db=20.0,
            span_texts=["这个季度先把声纹自动优化做上线。"],
        )
        # Another speaker in the exact same window must never merge (cannot-link)
        _seed_mac_source_with_cluster(
            self.store, self.vp, self.pipeline,
            source_id=src1, window_id="w1", cluster_key="w1:S03", raw_tag="S03",
            speaker_label="说话人 2", embedding=_mix((v_colleague, 0.85), (v_other_guest, 0.52)),
            recorded_at=day1, clean_seconds=2.2, snr_db=15.0,
            span_texts=["我也同意这个安排。"],
        )
        _, s2_spans, _ = _seed_mac_source_with_cluster(
            self.store, self.vp, self.pipeline,
            source_id=src2, window_id="w2", cluster_key="w2:S01", raw_tag="S01",
            speaker_label="说话人 1", embedding=_mix((v_colleague, 0.95), (_basis(8), 0.25)),
            recorded_at=day2, clean_seconds=3.8, snr_db=17.0,
            span_texts=["我刚测完真机延迟很低。"],
        )
        # Grey-zone owner fragment (sim ~0.53 to owner) across two recordings must NOT seed a fake guest
        v_grey = _mix((v_owner, 0.53), (_basis(9), 0.848))
        for idx, ts in enumerate((day1, day2)):
            _seed_mac_source_with_cluster(
                self.store, self.vp, self.pipeline,
                source_id=f"{uuid.uuid4()}/{uuid.uuid4()}", window_id=f"wg{idx}",
                cluster_key=f"wg{idx}:S01", raw_tag="S01", speaker_label="说话人 1",
                embedding=v_grey, recorded_at=ts, clean_seconds=3.5, snr_db=14.0,
                span_texts=["噪音比较大的一句话。"],
            )
        # 3rd short fragment of colleague (< GUEST_MIN_CLEAN_SECONDS=1.5) to verify rematch sweep on claim
        _, s3_spans, _ = _seed_mac_source_with_cluster(
            self.store, self.vp, self.pipeline,
            source_id=src3, window_id="w3", cluster_key="w3:S01", raw_tag="S01",
            speaker_label="说话人 1", embedding=_mix((v_colleague, 0.94), (_basis(10), 0.30)),
            recorded_at=day2 + 60, clean_seconds=1.1, snr_db=16.0,
            span_texts=["好的。"],
        )

        # Verify SQLite index usage on unmatched cluster scan
        plan_rows = self.store.db.execute(
            """
            EXPLAIN QUERY PLAN
            SELECT source_id, cluster_key FROM session_speaker_clusters
            WHERE matched_profile_id IS NULL AND locked_by_user = 0 AND embedding IS NOT NULL AND updated_at >= 0
            ORDER BY updated_at DESC LIMIT 600
            """
        ).fetchall()
        plan_text = " ".join(str(r[3]) for r in plan_rows)
        self.assertIn("idx_clusters_unmatched_updated", plan_text)

        guests = self.vp.list_unclaimed_guests()
        self.assertEqual(len(guests), 1, guests)
        guest = guests[0]
        self.assertEqual(guest["recording_count"], 2)
        self.assertEqual(guest["day_count"], 2)
        self.assertEqual(guest["cluster_count"], 2)
        self.assertIn("声纹自动优化", guest["sample_excerpt"])
        self.assertIsNotNone(guest["preview_clip"])
        self.assertEqual(guest["preview_clip"]["chunk_id"], s1_chunk)
        self.assertGreater(guest["preview_clip"]["end_us"], guest["preview_clip"]["start_us"])

        # Acoustic cross-day recurrence should make a single-source recurring speaker proposal eligible
        proposal_res = speaker_proposals.propose(
            self.store,
            src1,
            "Alex",
            is_owner=False,
            span_ids=s1_spans,
            scope="selection",
            reason="在会议中提到声纹自动优化",
            importance="recurring",
            benefit="后续会议自动标出 Alex",
        )
        self.assertTrue(proposal_res["eligible_for_question"], proposal_res)

        # Dismissing suppresses the guest from list_unclaimed_guests
        self.vp.dismiss_unclaimed_guest(clusters=guest["clusters"])
        self.assertEqual(self.vp.list_unclaimed_guests(), [])

        # Explicitly claiming later still works, clears matching dismissal, updates all sources + rematches src3!
        rev1_before = self.store.db.execute("SELECT revision FROM sources WHERE id=?", (src1,)).fetchone()["revision"]
        claim = self.vp.claim_unclaimed_guest(
            clusters=guest["clusters"],
            target_name="Alex",
            is_owner=False,
            enroll_voiceprint=True,
            rematch_history=True,
        )
        self.assertTrue(claim["success"])
        self.assertEqual(claim["target_name"], "Alex")
        self.assertEqual(claim["enrolled_samples"], 2)
        self.assertIn(src1, claim["touched_sources"])
        self.assertIn(src2, claim["touched_sources"])
        self.assertIsNotNone(claim["rematch"])
        self.assertIn(src3, claim["rematch"]["touched_sources"])

        rev1_after = self.store.db.execute("SELECT revision FROM sources WHERE id=?", (src1,)).fetchone()["revision"]
        self.assertNotEqual(rev1_before, rev1_after)

        # Verify src3 short span got rematched to Alex
        src3_payload = json.loads(self.store.db.execute("SELECT payload FROM sources WHERE id=?", (src3,)).fetchone()["payload"])
        self.assertEqual(src3_payload["spans"][0]["speaker"], "Alex")
        self.assertEqual(src3_payload["spans"][0]["voice_profile_id"], claim["profile_id"])
        self.assertEqual(self.vp.list_unclaimed_guests(), [])

    def test_http_guest_endpoints_and_route_allowlist(self) -> None:
        for method, path in [
            ("GET", "/context/v1/voiceprints/profiles?include_guests=1"),
            ("GET", "/context/v1/voiceprints/guests"),
            ("GET", "/context/v1/voiceprints/guests?limit=6&min_recordings=2"),
            ("POST", "/context/v1/voiceprints/guests/claim"),
            ("POST", "/context/v1/voiceprints/guests/dismiss"),
        ]:
            self.assertIsNotNone(permitted_route(method, path), f"Route rejected: {method} {path}")

        api_key = "vp-test-key-" + uuid.uuid4().hex
        (self.data_dir / "api-key").write_text(api_key, encoding="utf-8")
        data_port = _free_port()
        connection = {
            "port": _free_port(),
            "base_url": f"http://127.0.0.1:{_free_port()}",
            "data_url": f"http://127.0.0.1:{data_port}",
            "workspace_id": str(uuid.uuid4()),
            "assistant_id": str(uuid.uuid4()),
            "instance_id": str(uuid.uuid4()),
        }
        # Seed recurring guest across two recordings before starting ContextService
        v_guest = _basis(12)
        now = time.time()
        for idx, ts in enumerate((now - 90000, now - 600)):
            _seed_mac_source_with_cluster(
                self.store, self.vp, self.pipeline,
                source_id=f"{uuid.uuid4()}/{uuid.uuid4()}",
                window_id=f"hw{idx}",
                cluster_key=f"hw{idx}:S01",
                raw_tag="S01",
                speaker_label="说话人 1",
                embedding=_mix((v_guest, 0.96), (_basis(13 + idx), 0.22)),
                recorded_at=ts,
                clean_seconds=4.0,
                span_texts=[f"测试常客语音第 {idx + 1} 段。"],
            )

        svc = ContextService(self.data_dir, connection)
        svc.start()
        base = f"http://127.0.0.1:{data_port}"
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

        def _req(method: str, path: str, body: dict | None = None) -> tuple[int, dict]:
            hdrs = {"Authorization": f"Bearer {api_key}"}
            raw = None
            if body is not None:
                hdrs["Content-Type"] = "application/json"
                raw = json.dumps(body, ensure_ascii=False).encode("utf-8")
            req = urllib.request.Request(base + path, data=raw, headers=hdrs, method=method)
            with opener.open(req, timeout=10) as resp:
                return resp.status, json.loads(resp.read().decode("utf-8"))

        try:
            # PATCH speech settings toggles auto_adapt_voiceprints
            code, st = _req("PATCH", "/v1/speech/settings", {"auto_adapt_voiceprints": False})
            self.assertEqual(code, 200)
            self.assertFalse(st["auto_adapt_voiceprints"])
            code, st2 = _req("GET", "/v1/speech/settings")
            self.assertEqual(code, 200)
            self.assertFalse(st2["auto_adapt_voiceprints"])

            # Single-RTT roster endpoint returns both profiles and unclaimed_guests
            code, roster = _req("GET", "/v1/voiceprints/profiles?include_guests=1")
            self.assertEqual(code, 200)
            self.assertIn("profiles", roster)
            self.assertEqual(len(roster["unclaimed_guests"]), 1)

            # Standalone guests endpoint matches
            code, guests_resp = _req("GET", "/v1/voiceprints/guests")
            self.assertEqual(code, 200)
            self.assertEqual(len(guests_resp["guests"]), 1)
            guest = guests_resp["guests"][0]

            # Claim via HTTP
            code, claimed = _req(
                "POST",
                "/v1/voiceprints/guests/claim",
                {"clusters": guest["clusters"], "target_name": "Dana", "enroll_voiceprint": True},
            )
            self.assertEqual(code, 200)
            self.assertTrue(claimed["success"])
            self.assertEqual(claimed["target_name"], "Dana")

            code, roster_after = _req("GET", "/v1/voiceprints/profiles?include_guests=1")
            self.assertEqual(code, 200)
            self.assertEqual(len(roster_after["unclaimed_guests"]), 0)
            self.assertTrue(any(p["name"] == "Dana" for p in roster_after["profiles"]))
        finally:
            svc.close()

    def test_cone_mode_auto_adapt_requires_strong_centered_confidence(self) -> None:
        v_owner = _basis(30)
        owner = self.vp.create_or_update_profile(name="我", is_owner=True)
        self.vp.add_sample(owner["id"], v_owner, source_kind="enrollment", clean_seconds=5.0)
        v_novel = _mix((v_owner, 0.80), (_basis(31), 0.60))

        # High raw score under locked_cone but weak centered_score (<0.50) must be rejected
        weak_cone = {
            "S01": {
                "profile_id": owner["id"],
                "embedding": v_novel,
                "score": 0.80,
                "margin": 0.16,
                "centered_score": 0.38,
                "match_reason": "locked_cone",
                "clean_seconds": 4.5,
                "snr_db": 18.0,
            }
        }
        self.assertEqual(self.vp.maybe_auto_adapt_from_window("l/cone-weak", weak_cone, {"S01": ["sp-1"]}), [])

        # Strong centered_score (>=0.50) + strong margin (>=0.14) passes
        strong_cone = dict(weak_cone)
        strong_cone["S01"] = {**weak_cone["S01"], "centered_score": 0.58}
        self.assertEqual(len(self.vp.maybe_auto_adapt_from_window("l/cone-strong", strong_cone, {"S01": ["sp-2"]})), 1)

    def test_transductive_acoustic_auto_claim_into_known_profile(self) -> None:
        v_alice = _basis(100)
        v_bob = _basis(101)
        alice = self.vp.create_or_update_profile(name="Alice")
        bob = self.vp.create_or_update_profile(name="Bob")
        self.vp.add_sample(alice["id"], v_alice, source_kind="enrollment", clean_seconds=5.0)
        self.vp.add_sample(bob["id"], v_bob, source_kind="enrollment", clean_seconds=5.0)

        # Two noisy far-field recordings of Alice that individually sit below 0.56 (~0.55),
        # sharing a far-field room component with opposite orthogonal noise so their pooled
        # centroid cancels noise (~0.59 >= 0.56) and clusters cleanly (~0.73 >= 0.60).
        room = _basis(104)
        v_far_1 = _mix((v_alice, 0.55), (room, 0.75), (_basis(102), 0.367))
        v_far_2 = _mix((v_alice, 0.55), (room, 0.75), (_basis(102), -0.367))
        self.assertLess(cosine(v_far_1, v_alice), 0.56)
        self.assertLess(cosine(v_far_2, v_alice), 0.56)
        self.assertGreater(cosine(v_far_1, v_far_2), 0.60)

        now = time.time()
        src1 = f"{uuid.uuid4()}/{uuid.uuid4()}"
        src2 = f"{uuid.uuid4()}/{uuid.uuid4()}"
        _seed_mac_source_with_cluster(
            self.store, self.vp, self.pipeline,
            source_id=src1, window_id="tf1", cluster_key="tf1:S01", raw_tag="S01",
            speaker_label="说话人 1", embedding=v_far_1, recorded_at=now - 7200,
            clean_seconds=3.5, snr_db=14.0, span_texts=["我在会议室远处说话第一句。"],
        )
        _seed_mac_source_with_cluster(
            self.store, self.vp, self.pipeline,
            source_id=src2, window_id="tf2", cluster_key="tf2:S01", raw_tag="S01",
            speaker_label="说话人 1", embedding=v_far_2, recorded_at=now - 3600,
            clean_seconds=3.5, snr_db=14.0, span_texts=["我在会议室远处说话第二句。"],
        )

        res = self.vp.auto_claim_recurring_voices(auto_claim_enabled=True, auto_adapt_enabled=True)
        self.assertEqual(res["acoustic_claimed_clusters"], 2, res)
        self.assertIn(src1, res["touched_sources"])
        self.assertIn(src2, res["touched_sources"])
        p1 = json.loads(self.store.db.execute("SELECT payload FROM sources WHERE id=?", (src1,)).fetchone()["payload"])
        p2 = json.loads(self.store.db.execute("SELECT payload FROM sources WHERE id=?", (src2,)).fetchone()["payload"])
        self.assertEqual(p1["spans"][0]["speaker"], "Alice")
        self.assertEqual(p2["spans"][0]["speaker"], "Alice")

    def test_cross_recording_semantic_acoustic_consensus_auto_claim_and_rollback(self) -> None:
        # Prepare existing person memory file to verify auto-linking
        people_dir = self.data_dir / "memories" / "people"
        people_dir.mkdir(parents=True, exist_ok=True)
        (people_dir / "李四.md").write_text("# 李四（产品负责）\n\n协作同事。\n", encoding="utf-8")

        v_lisi = _basis(120)
        now = time.time()
        src1 = f"{uuid.uuid4()}/{uuid.uuid4()}"
        src2 = f"{uuid.uuid4()}/{uuid.uuid4()}"
        src3 = f"{uuid.uuid4()}/{uuid.uuid4()}"

        _, sp1, _ = _seed_mac_source_with_cluster(
            self.store, self.vp, self.pipeline,
            source_id=src1, window_id="ls1", cluster_key="ls1:S01", raw_tag="S01",
            speaker_label="说话人 1", embedding=_mix((v_lisi, 0.96), (_basis(121), 0.25)),
            recorded_at=now - 86400 * 2, clean_seconds=4.2, snr_db=18.0,
            span_texts=["我是李四，这周我跟进发布节奏。"],
        )
        _, sp2, _ = _seed_mac_source_with_cluster(
            self.store, self.vp, self.pipeline,
            source_id=src2, window_id="ls2", cluster_key="ls2:S01", raw_tag="S01",
            speaker_label="说话人 1", embedding=_mix((v_lisi, 0.95), (_basis(122), 0.28)),
            recorded_at=now - 1800, clean_seconds=3.9, snr_db=17.0,
            span_texts=["李四这边已经验收完毕。"],
        )
        # 3rd short fragment that Dream hasn't proposed yet — should be swept by rematch after auto-claim!
        _seed_mac_source_with_cluster(
            self.store, self.vp, self.pipeline,
            source_id=src3, window_id="ls3", cluster_key="ls3:S01", raw_tag="S01",
            speaker_label="说话人 1", embedding=_mix((v_lisi, 0.94), (_basis(123), 0.31)),
            recorded_at=now - 600, clean_seconds=1.1, snr_db=16.0,
            span_texts=["收到。"],
        )

        # Single recording proposal stays pending (no hasty auto-claim from one turn)
        p1 = speaker_proposals.propose(
            self.store, src1, "李四", is_owner=False, span_ids=sp1, scope="selection",
            reason="自报姓名李四", importance="recurring", benefit="自动识别李四",
        )
        self.assertEqual(p1["state"], "pending")

        # Second independent recording proposal + matching 192-d voiceprint triggers automatic claim!
        p2 = speaker_proposals.propose(
            self.store, src2, "李四", is_owner=False, span_ids=sp2, scope="selection",
            reason="第二次会议中确认为李四", importance="recurring", benefit="自动识别李四",
        )
        self.assertEqual(p2["state"], "auto_applied", p2)
        self.assertTrue(p2.get("auto_claimed"))
        self.assertFalse(p2.get("eligible_for_question"))

        prof = self.vp.find_profile_by_name("李四")
        self.assertIsNotNone(prof)
        self.assertTrue(prof["auto_claimed"])
        self.assertEqual(prof["memory_file"], "people/李四.md")
        self.assertEqual(self.vp.list_unclaimed_guests(), [])
        # Chat should not ask about already auto_applied proposals
        self.assertIsNone(speaker_proposals.next_question(self.store))

        # Verify all 3 recordings (including short fragment src3) are labeled 李四
        for sid in (src1, src2, src3):
            pl = json.loads(self.store.db.execute("SELECT payload FROM sources WHERE id=?", (sid,)).fetchone()["payload"])
            self.assertEqual(pl["spans"][0]["speaker"], "李四")

        # Rollback check: rejecting src1 removes its auto_claim sample and strips the label
        self.vp.reject_speaker_match(source_id=src1, profile_id=prof["id"], cluster_key="ls1:S01")
        rem = self.store.db.execute(
            "SELECT COUNT(*) FROM voice_embeddings WHERE profile_id=? AND source_kind='auto_claim' AND origin_source_id=?",
            (prof["id"], src1),
        ).fetchone()[0]
        self.assertEqual(rem, 0)

        # Negative acoustic check: two orthogonal voices both proposed as "王五" must NOT auto-claim!
        src_w1 = f"{uuid.uuid4()}/{uuid.uuid4()}"
        src_w2 = f"{uuid.uuid4()}/{uuid.uuid4()}"
        _, sp_w1, _ = _seed_mac_source_with_cluster(
            self.store, self.vp, self.pipeline,
            source_id=src_w1, window_id="ww1", cluster_key="ww1:S01", raw_tag="S01",
            speaker_label="说话人 1", embedding=_basis(140), recorded_at=now - 86400,
            clean_seconds=4.0, span_texts=["王五一号。"],
        )
        _, sp_w2, _ = _seed_mac_source_with_cluster(
            self.store, self.vp, self.pipeline,
            source_id=src_w2, window_id="ww2", cluster_key="ww2:S01", raw_tag="S01",
            speaker_label="说话人 1", embedding=_basis(141), recorded_at=now - 500,
            clean_seconds=4.0, span_texts=["王五二号。"],
        )
        pw1 = speaker_proposals.propose(
            self.store, src_w1, "王五", is_owner=False, span_ids=sp_w1, scope="selection",
            reason="疑似王五", importance="recurring", benefit="识别王五",
        )
        pw2 = speaker_proposals.propose(
            self.store, src_w2, "王五", is_owner=False, span_ids=sp_w2, scope="selection",
            reason="疑似王五", importance="recurring", benefit="识别王五",
        )
        self.assertEqual(pw1["state"], "pending")
        self.assertEqual(pw2["state"], "pending")
        self.assertIsNone(self.vp.find_profile_by_name("王五"))

    def test_chat_proposal_decide_syncs_mac_voiceprint_and_skips_named_overrides_in_guests(self) -> None:
        v_zhao = _basis(150)
        now = time.time()
        src1 = f"{uuid.uuid4()}/{uuid.uuid4()}"
        src2 = f"{uuid.uuid4()}/{uuid.uuid4()}"
        _, sp1, _ = _seed_mac_source_with_cluster(
            self.store, self.vp, self.pipeline,
            source_id=src1, window_id="zh1", cluster_key="zh1:S01", raw_tag="S01",
            speaker_label="说话人 1", embedding=_mix((v_zhao, 0.97), (_basis(151), 0.22)),
            recorded_at=now - 86400, clean_seconds=4.0, span_texts=["我是赵六，下周对齐。"],
        )
        _seed_mac_source_with_cluster(
            self.store, self.vp, self.pipeline,
            source_id=src2, window_id="zh2", cluster_key="zh2:S01", raw_tag="S01",
            speaker_label="说话人 1", embedding=_mix((v_zhao, 0.96), (_basis(152), 0.26)),
            recorded_at=now - 1000, clean_seconds=3.8, span_texts=["好的下周见。"],
        )

        # Before confirmation, user explicitly naming src1's span via override excludes src1 from unclaimed guests
        prop = speaker_proposals.propose(
            self.store, src1, "赵六", is_owner=False, span_ids=sp1, scope="selection",
            reason="自报姓名赵六", importance="task", benefit="明确下周对齐负责人",
        )
        self.assertEqual(prop["state"], "pending")
        with self.store.write():
            self.store.db.execute("UPDATE speaker_proposals SET delivered=? WHERE id=?", (now - 10, prop["proposal_id"]))
        decided = speaker_proposals.decide(self.store, prop["proposal_id"], True, "op-zhao-1")
        self.assertEqual(decided["state"], "applied")
        self.assertTrue(decided.get("mac_voiceprint_enrolled"))

        # Confirming in chat enrolled Mac voiceprint AND automatically rematched src2!
        prof = self.vp.find_profile_by_name("赵六")
        self.assertIsNotNone(prof)
        self.assertFalse(prof["auto_claimed"])  # user-confirmed, not auto-claimed
        p2 = json.loads(self.store.db.execute("SELECT payload FROM sources WHERE id=?", (src2,)).fetchone()["payload"])
        self.assertEqual(p2["spans"][0]["speaker"], "赵六")
        self.assertEqual(self.vp.list_unclaimed_guests(), [])


if __name__ == "__main__":
    unittest.main()

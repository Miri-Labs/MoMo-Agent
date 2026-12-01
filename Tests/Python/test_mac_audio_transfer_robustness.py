"""TDD Robustness Tests for Mac-side Audio Chunk Ingestion & Transfer Seams.

Covers:
  - Slice 1: Out-of-order Watch/iPhone chunk arrival with duplicate chunk_seq MUST NOT overwrite
    a different chunk_id, and window assembly + listing MUST order by (recorded_at, chunk_id).
    Also tests automatic schema migration of an existing DB created with UNIQUE(source_id, chunk_seq).
  - Slice 3: Matching retransmission MUST repair a missing or corrupted audio file on disk before
    returning an accepted receipt (never blindly deduplicating when bytes are gone/corrupted).
"""
from __future__ import annotations

import hashlib
import sqlite3
import sys
import tempfile
import unittest
import time
import uuid
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "Apps/MacApp/Context"))

from context_store import ContextStore
from mac_audio_pipeline import MacAudioPipeline


def _fake_wav(seed: bytes, length: int = 4096) -> bytes:
    return b"RIFF" + (seed * (length // len(seed) + 1))[:length]


class FakeSpeechBridge:
    def __init__(self):
        self.transcribed_paths: list[list[str]] = []

    def vad(self, audio_path: str, threshold: float = 0.45) -> dict:
        return {"has_speech": True, "speech_seconds": 10.0, "duration_sec": 30.0, "intervals": [[0.0, 10.0]]}

    def transcribe_window(self, audio_paths: list[str], **kwargs) -> dict:
        self.transcribed_paths.append(list(audio_paths))
        return {
            "segments": [
                {"speaker_tag": "S01", "start_sec": 0.5, "end_sec": 5.0, "text": "第一分钟内容"},
                {"speaker_tag": "S01", "start_sec": 31.0, "end_sec": 35.0, "text": "第二分钟内容"},
            ],
            "speaker_embeddings": [],
        }


class MacAudioTransferRobustnessTests(unittest.TestCase):
    def test_playback_clip_keeps_the_selected_sound_and_length(self):
        import array
        import io
        import math
        import wave
        import av
        from audio_playback_clip import playback_clip

        rate = 16000
        with tempfile.TemporaryDirectory() as folder:
            audio = Path(folder) / "two-tones.wav"
            with wave.open(str(audio), "wb") as writer:
                writer.setparams((1, 2, rate, 0, "NONE", ""))
                samples = array.array("h", (round(8000 * math.sin(2 * math.pi * i *
                    (220 if i < rate else 880) / rate)) for i in range(2 * rate)))
                writer.writeframes(samples.tobytes())
            for offset, frequency in [(0, 220), (1_000_000, 880)]:
                payload = playback_clip(audio, offset, offset + 750_000)
                with av.open(io.BytesIO(payload)) as decoded:
                    self.assertEqual(decoded.duration, 750_000)
                    converter = av.AudioResampler(format="s16", layout="mono", rate=rate)
                    samples = array.array("h")
                    for frame in decoded.decode(audio=0):
                        for mono in converter.resample(frame):
                            samples.frombytes(bytes(mono.planes[0])[:mono.samples * 2])
                    middle = samples[rate // 8:rate * 5 // 8]
                    crossings = sum(a < 0 <= b for a, b in zip(middle, middle[1:]))
                    self.assertAlmostEqual(crossings * 2, frequency, delta=4)
            with self.assertRaises(ValueError):
                playback_clip(audio, 0, 9_000_000)

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="momo-transfer-tdd-")
        self.data_dir = Path(self.tmp.name) / "agent-data"
        self.ctx_dir = self.data_dir / "context"
        self.ctx_dir.mkdir(parents=True)
        self.store = ContextStore(self.ctx_dir)
        self.pipeline = MacAudioPipeline(self.store, data_dir=self.data_dir)

    def tearDown(self):
        self.store.close()
        self.tmp.cleanup()

    def test_transient_inference_failures_survive_restart_without_blocking_another_recording(self):
        from unittest.mock import patch
        import urllib.error

        def ingest(seed):
            cid = str(uuid.uuid4())
            audio = _fake_wav(seed)
            self.pipeline.ingest_audio_chunk(meta={
                "chunk_id": cid, "library_id": str(uuid.uuid4()), "session_id": str(uuid.uuid4()),
                "device_id": str(uuid.uuid4()), "chunk_seq": 0, "recorded_at": 1000.0,
                "duration_sec": 30.0, "codec": "wav", "sha256": hashlib.sha256(audio).hexdigest(),
            }, audio_bytes=audio)
            return cid

        cid = ingest(b"RETRY")
        bridge = FakeSpeechBridge()
        def retry_at():
            return self.store.db.execute("SELECT retry_at FROM audio_chunks WHERE chunk_id=?", (cid,)).fetchone()[0]

        now = time.time()
        for attempt in range(4):
            with patch("mac_audio_pipeline.time.time", return_value=now), patch.object(
                bridge, "transcribe_window", side_effect=urllib.error.HTTPError("local", 503, "unavailable", {}, None)
            ):
                result = self.pipeline.process_next_batch(bridge, flush_immediately=True)
                self.assertEqual(result["status"], "pending")
                self.assertAlmostEqual(retry_at() - now, 5 * 2**attempt)
                self.assertIsNone(self.pipeline.process_next_batch(bridge, flush_immediately=True))
            if attempt == 0:
                ingest(b"HEALTHY")
                with patch("mac_audio_pipeline.time.time", return_value=now):
                    self.assertEqual(self.pipeline.process_next_batch(bridge, flush_immediately=True)["status"], "done")
                self.store.close()
                self.store = ContextStore(self.ctx_dir)
                self.pipeline = MacAudioPipeline(self.store, data_dir=self.data_dir)
                self.pipeline.recover_interrupted()
            now = retry_at() + 1
        with patch("mac_audio_pipeline.time.time", return_value=now):
            self.assertEqual(self.pipeline.process_next_batch(bridge, flush_immediately=True)["status"], "done")
        self.assertEqual(retry_at(), 0)

    def test_slice1_out_of_order_chunks_with_same_chunk_seq_never_overwrite_each_other(self):
        """Watch delivers minute 2 before minute 1; even if both arrive with chunk_seq=0,
        Mac MUST preserve both distinct chunk_ids and assemble them chronologically by recorded_at."""
        lib_id = str(uuid.uuid4())
        sess_id = str(uuid.uuid4())
        dev_id = str(uuid.uuid4())
        t0 = 1_750_000_000.0

        minute2_id = str(uuid.uuid4())
        minute2_bytes = _fake_wav(b"MINUTE_TWO_")
        minute1_id = str(uuid.uuid4())
        minute1_bytes = _fake_wav(b"MINUTE_ONE_")

        # Minute 2 arrives FIRST with chunk_seq=0 (simulating partial local view on iPhone)
        r2 = self.pipeline.ingest_audio_chunk(
            meta={
                "chunk_id": minute2_id,
                "library_id": lib_id,
                "session_id": sess_id,
                "device_id": dev_id,
                "chunk_seq": 0,
                "recorded_at": t0 + 30.0,
                "duration_sec": 30.0,
                "codec": "wav",
                "sha256": hashlib.sha256(minute2_bytes).hexdigest(),
            },
            audio_bytes=minute2_bytes,
        )
        self.assertTrue(r2["accepted"])

        # Minute 1 arrives LATER, also claiming chunk_seq=0
        r1 = self.pipeline.ingest_audio_chunk(
            meta={
                "chunk_id": minute1_id,
                "library_id": lib_id,
                "session_id": sess_id,
                "device_id": dev_id,
                "chunk_seq": 0,
                "recorded_at": t0,
                "duration_sec": 30.0,
                "codec": "wav",
                "sha256": hashlib.sha256(minute1_bytes).hexdigest(),
            },
            audio_bytes=minute1_bytes,
        )
        self.assertTrue(r1["accepted"])
        self.assertFalse(r1["deduplicated"])

        source_id = f"{lib_id}/{sess_id}"
        listed = self.pipeline.list_source_audio_chunks(source_id)
        self.assertEqual(
            [c["chunk_id"] for c in listed],
            [minute1_id, minute2_id],
            "Both out-of-order chunks must survive and be listed in chronological recorded_at order",
        )
        self.assertTrue(all(c["exists"] for c in listed))

        # Window transcription MUST feed minute 1 BEFORE minute 2
        bridge = FakeSpeechBridge()
        self.pipeline.process_next_batch(bridge, flush_immediately=True)
        self.assertEqual(len(bridge.transcribed_paths), 1)
        ordered_files = bridge.transcribed_paths[0]
        self.assertEqual(len(ordered_files), 2)
        self.assertEqual(Path(ordered_files[0]).read_bytes(), minute1_bytes)
        self.assertEqual(Path(ordered_files[1]).read_bytes(), minute2_bytes)

    def test_slice1_legacy_db_with_unique_source_seq_migrates_cleanly(self):
        """An existing Mac database created before this fix (with UNIQUE(source_id, chunk_seq))
        must automatically migrate without losing existing chunks so out-of-order arrivals succeed."""
        legacy_dir = Path(self.tmp.name) / "legacy-agent"
        legacy_ctx = legacy_dir / "context"
        legacy_ctx.mkdir(parents=True)
        legacy_store = ContextStore(legacy_ctx)
        # Replace audio_chunks with the legacy schema explicitly WITH UNIQUE(source_id, chunk_seq)
        legacy_store.db.executescript(
            """
            DROP TABLE IF EXISTS audio_chunks;
            CREATE TABLE audio_chunks (
                chunk_id TEXT PRIMARY KEY,
                library_id TEXT NOT NULL,
                session_id TEXT NOT NULL,
                source_id TEXT NOT NULL,
                device_id TEXT NOT NULL,
                chunk_seq INTEGER NOT NULL,
                recorded_at REAL NOT NULL,
                duration_sec REAL NOT NULL,
                timezone_offset INTEGER,
                source_kind TEXT NOT NULL DEFAULT 'watch',
                codec TEXT NOT NULL DEFAULT 'aac',
                sample_rate INTEGER NOT NULL DEFAULT 16000,
                sha256 TEXT NOT NULL,
                byte_size INTEGER NOT NULL,
                relative_path TEXT NOT NULL,
                vad_status TEXT NOT NULL DEFAULT 'pending',
                speech_seconds REAL NOT NULL DEFAULT 0.0,
                vad_intervals TEXT NOT NULL DEFAULT '[]',
                transcription_status TEXT NOT NULL DEFAULT 'pending',
                window_id TEXT,
                error TEXT,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                UNIQUE(source_id, chunk_seq)
            );
            """
        )
        legacy_store._audio_pipeline_schema_ready = False
        try:
            pipe = MacAudioPipeline(legacy_store, data_dir=legacy_dir)
            lib_id, sess_id, dev_id = str(uuid.uuid4()), str(uuid.uuid4()), str(uuid.uuid4())
            b1, b2 = _fake_wav(b"LEGACY_B_"), _fake_wav(b"LEGACY_A_")
            c2_id, c1_id = str(uuid.uuid4()), str(uuid.uuid4())
            pipe.ingest_audio_chunk(
                meta={
                    "chunk_id": c2_id, "library_id": lib_id, "session_id": sess_id, "device_id": dev_id,
                    "chunk_seq": 0, "recorded_at": 1_750_000_030.0, "duration_sec": 30.0, "codec": "wav",
                    "sha256": hashlib.sha256(b1).hexdigest(),
                },
                audio_bytes=b1,
            )
            pipe.ingest_audio_chunk(
                meta={
                    "chunk_id": c1_id, "library_id": lib_id, "session_id": sess_id, "device_id": dev_id,
                    "chunk_seq": 0, "recorded_at": 1_750_000_000.0, "duration_sec": 30.0, "codec": "wav",
                    "sha256": hashlib.sha256(b2).hexdigest(),
                },
                audio_bytes=b2,
            )
            listed = pipe.list_source_audio_chunks(f"{lib_id}/{sess_id}")
            self.assertEqual([c["chunk_id"] for c in listed], [c1_id, c2_id])
        finally:
            legacy_store.close()

    def test_slice3_retransmission_repairs_missing_or_corrupted_disk_audio_before_acknowledging(self):
        """If Mac's stored audio file was deleted or corrupted on disk, a matching SHA-256 retransmission
        MUST rewrite and fsync the file before returning accepted=True."""
        lib_id = str(uuid.uuid4())
        sess_id = str(uuid.uuid4())
        dev_id = str(uuid.uuid4())
        chunk_id = str(uuid.uuid4())
        wav_bytes = _fake_wav(b"REPAIR_ME_")
        sha = hashlib.sha256(wav_bytes).hexdigest()
        meta = {
            "chunk_id": chunk_id,
            "library_id": lib_id,
            "session_id": sess_id,
            "device_id": dev_id,
            "chunk_seq": 0,
            "recorded_at": 1_750_000_000.0,
            "duration_sec": 15.0,
            "codec": "wav",
            "sha256": sha,
        }
        first = self.pipeline.ingest_audio_chunk(meta=meta, audio_bytes=wav_bytes)
        self.assertTrue(first["accepted"] and not first["deduplicated"])

        row = self.store.db.execute("SELECT relative_path FROM audio_chunks WHERE chunk_id=?", (chunk_id,)).fetchone()
        stored_file = self.store.directory / row["relative_path"]
        self.assertTrue(stored_file.is_file())

        def verified_source():
            status = self.pipeline.batch_chunk_status([chunk_id], verify_files=True)
            self.assertTrue(status["files_verified"])
            return status["statuses"][chunk_id].get("verified_source_id")

        self.assertEqual(verified_source(), f"{lib_id}/{sess_id}")
        other_source = dict(meta, session_id=str(uuid.uuid4()))
        with self.assertRaisesRegex(ValueError, "another source"):
            self.pipeline.ingest_audio_chunk(meta=other_source, audio_bytes=wav_bytes)
        rejected = self.pipeline.ingest_audio_chunks_batch([(other_source, wav_bytes)])
        self.assertFalse(rejected["results"][0]["accepted"])
        self.assertNotIn("verified_source_id", self.pipeline.batch_chunk_status([chunk_id])["statuses"][chunk_id])
        with self.assertRaises(ValueError):
            self.pipeline.batch_chunk_status([chunk_id] * 25, verify_files=True)

        # Case A: File vanishes on disk -> retransmission must restore it!
        stored_file.unlink()
        self.assertFalse(stored_file.is_file())
        self.assertIsNone(verified_source())
        second = self.pipeline.ingest_audio_chunk(meta=meta, audio_bytes=wav_bytes)
        self.assertTrue(second["accepted"])
        self.assertTrue(stored_file.is_file(), "Retransmission must restore missing audio file on disk")
        self.assertEqual(stored_file.read_bytes(), wav_bytes)

        # Case B: File is truncated/corrupted on disk AND VAD already marked failed -> retransmission must repair AND re-queue!
        stored_file.write_bytes(bytes(len(wav_bytes)))
        self.assertIsNone(verified_source())
        with self.store.write():
            self.store.db.execute(
                "UPDATE audio_chunks SET vad_status='error', transcription_status='failed', error='Missing audio file' WHERE chunk_id=?",
                (chunk_id,),
            )
        third = self.pipeline.ingest_audio_chunk(meta=meta, audio_bytes=wav_bytes)
        self.assertTrue(third["accepted"])
        self.assertTrue(third["repaired"])
        self.assertEqual(verified_source(), f"{lib_id}/{sess_id}")
        self.assertEqual(third["transcription_status"], "pending", "Repaired failed chunk must reset to pending for VAD/transcription")
        self.assertEqual(stored_file.read_bytes(), wav_bytes, "Retransmission must repair corrupted audio file on disk")

    def test_batch_ingest_commits_healthy_and_isolates_corrupt_chunk_with_dedup(self):
        """POST /v1/audio/chunks/batch must commit healthy chunks in one transaction, isolate SHA mismatch
        per-chunk without failing neighbors, deduplicate cleanly on retry, and be allowlisted in rtc_transport."""
        import importlib.util
        if importlib.util.find_spec("aiohttp") is not None:
            access_dir = str(Path(__file__).resolve().parents[2] / "Apps" / "MacApp" / "Access")
            if access_dir not in sys.path:
                sys.path.insert(0, access_dir)
            from rtc_transport import permitted_route

            self.assertEqual(
                permitted_route("POST", "/context/v1/audio/chunks/batch"),
                ("/v1/audio/chunks/batch", True, False),
            )

        lib_id, sess_id, dev_id = str(uuid.uuid4()), str(uuid.uuid4()), str(uuid.uuid4())
        c1, c2, c3 = str(uuid.uuid4()), str(uuid.uuid4()), str(uuid.uuid4())
        b1, b2, b3 = _fake_wav(b"BATCH_1_"), _fake_wav(b"BATCH_2_"), _fake_wav(b"BATCH_3_")
        items = [
            ({
                "chunk_id": c1, "library_id": lib_id, "session_id": sess_id, "device_id": dev_id,
                "chunk_seq": 0, "recorded_at": 1_750_000_000.0, "duration_sec": 60.0, "codec": "wav",
                "sha256": hashlib.sha256(b1).hexdigest(),
            }, b1),
            ({
                "chunk_id": c2, "library_id": lib_id, "session_id": sess_id, "device_id": dev_id,
                "chunk_seq": 1, "recorded_at": 1_750_000_060.0, "duration_sec": 60.0, "codec": "wav",
                "sha256": "0" * 64,  # Corrupt SHA-256!
            }, b2),
            ({
                "chunk_id": c3, "library_id": lib_id, "session_id": sess_id, "device_id": dev_id,
                "chunk_seq": 2, "recorded_at": 1_750_000_120.0, "duration_sec": 60.0, "codec": "wav",
                "sha256": hashlib.sha256(b3).hexdigest(),
            }, b3),
        ]

        res = self.pipeline.ingest_audio_chunks_batch(items)
        results = res["results"]
        self.assertEqual(len(results), 3)
        self.assertTrue(results[0]["accepted"] and not results[0]["deduplicated"])
        self.assertFalse(results[1]["accepted"])
        self.assertIn("SHA-256 mismatch", results[1]["error"])
        self.assertTrue(results[2]["accepted"] and not results[2]["deduplicated"])

        # Replay of c1 + c3 must deduplicate cleanly without duplicating rows
        replay = self.pipeline.ingest_audio_chunks_batch([items[0], items[2]])
        self.assertTrue(all(r["accepted"] and r["deduplicated"] for r in replay["results"]))
        listed = self.pipeline.list_source_audio_chunks(f"{lib_id}/{sess_id}")
        self.assertEqual([c["chunk_id"] for c in listed], [c1, c3])


if __name__ == "__main__":
    unittest.main()

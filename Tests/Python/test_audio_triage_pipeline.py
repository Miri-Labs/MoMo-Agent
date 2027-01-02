import json
import sys
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from unittest.mock import MagicMock

REPO_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "Apps/MacApp/Context"))

import audio_pipeline  # noqa: E402
from context_store import ContextStore  # noqa: E402
from voiceprint_store import _cluster_half_key  # noqa: E402


class AudioTriagePipelineTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.ctx_dir = self.root / "context"
        self.ctx_dir.mkdir(parents=True, exist_ok=True)
        self.store = ContextStore(self.ctx_dir)
        self.pipeline = audio_pipeline.AudioPipeline(self.store, data_dir=self.root)

    def tearDown(self) -> None:
        self.store.close()
        self._tmp.cleanup()

    def test_audio_triage_mode_defaults_and_validation(self) -> None:
        settings = self.pipeline.read_settings()
        self.assertEqual(settings["audio_triage_mode"], "observe")

        updated = self.pipeline.update_settings({"audio_triage_mode": "surgical"})
        self.assertEqual(updated["audio_triage_mode"], "surgical")
        self.assertEqual(self.pipeline.read_settings()["audio_triage_mode"], "surgical")

        updated_off = self.pipeline.update_settings({"audio_triage_mode": "off"})
        self.assertEqual(updated_off["audio_triage_mode"], "off")

        with self.assertRaises(ValueError):
            self.pipeline.update_settings({"audio_triage_mode": "invalid_mode"})

    def test_bridge_client_forwards_source_kind_and_triage_fields(self) -> None:
        client = audio_pipeline.MacSpeechBridgeClient("http://127.0.0.1:8779", "test-key")
        captured: list[tuple[str, str, dict]] = []

        def fake_call(method, path, body=None, timeout=180.0):
            captured.append((method, path, dict(body or {})))
            return {"ok": True}

        client._call = fake_call  # type: ignore[method-assign]
        client.vad("/tmp/a.m4a", threshold=0.45, analyze_acoustic=True, source_kind="earphone")
        client.transcribe_window(
            ["/tmp/a.m4a"],
            hotwords=["MoMo"],
            language_hint="auto",
            lane="live",
            source_kind="earphone",
            ast_music_ratio=0.82,
            audio_triage_mode="surgical",
        )

        self.assertEqual(captured[0][1], "/internal/v1/vad")
        self.assertEqual(captured[0][2]["source_kind"], "earphone")
        self.assertEqual(captured[1][1], "/internal/v1/transcribe-window")
        self.assertEqual(captured[1][2]["source_kind"], "earphone")
        self.assertAlmostEqual(captured[1][2]["ast_music_ratio"], 0.82)
        self.assertEqual(captured[1][2]["audio_triage_mode"], "surgical")

    def test_vad_keeps_acoustic_tags_pure_stores_audio_quality_and_forwards_triage_to_transcribe(self) -> None:
        rel_path = "audio/2027-01-03/sess1/chunk0.m4a"
        audio_file = self.ctx_dir / rel_path
        audio_file.parent.mkdir(parents=True, exist_ok=True)
        audio_file.write_bytes(b"fake-m4a-bytes")

        now = time.time() - 30.0
        lib_id = str(uuid.uuid4())
        sess_id = str(uuid.uuid4())
        src_id = str(uuid.uuid4())
        dev_id = str(uuid.uuid4())
        with self.store.write():
            self.store.db.execute(
                """
                INSERT INTO audio_chunks(
                    chunk_id, library_id, session_id, source_id, device_id, chunk_seq,
                    recorded_at, duration_sec, timezone_offset, source_kind, codec, sample_rate,
                    sha256, byte_size, relative_path, vad_status, speech_seconds, vad_intervals,
                    transcription_status, created_at, updated_at
                ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """,
                (
                    "chunk-1", lib_id, sess_id, src_id, dev_id, 0,
                    now, 60.0, 28800, "earphone", "aac", 16000,
                    "abc123", 14, rel_path, "pending", 0.0, "[]",
                    "pending", now, now,
                ),
            )

        quality_blob = {
            "source_kind": "earphone",
            "route": "muffled_hf_shelf",
            "muffled": True,
            "rub_impact": False,
            "severe_impact": False,
            "strong_bgm": False,
            "high_noise": False,
            "elapsed_ms": 1.4,
            "metrics": {"p15_db": -45.2, "sub80_db": -14.3, "hf35_p90_db": -17.1},
        }
        bridge = MagicMock()
        bridge.vad.return_value = {
            "has_speech": True,
            "speech_seconds": 25.0,
            "intervals": [[1.0, 26.0]],
            "duration_sec": 60.0,
            "acoustic": None,
            "audio_quality": quality_blob,
        }
        bridge.acoustic.return_value = {
            "engine": "ast_audioset_coreml",
            "duration_sec": 60.0,
            "total_windows": 10,
            "elapsed_ms": 95.0,
            "speech_ratio": 0.7,
            "music_ratio": 0.72,
            "bgm_dominant": False,
            "media_likely": False,
            "tags": [],
            "scene_hints": [],
        }
        bridge.transcribe_window.return_value = {
            "segments": [
                {"start_sec": 1.0, "end_sec": 5.0, "speaker_tag": "S01", "text": "主路径句子"},
                {"start_sec": 10.0, "end_sec": 12.0, "speaker_tag": "BRAW_S02", "text": "救回的副说话人"},
            ],
            "speaker_embeddings": [],
            "raw_text": "[1.00][S01]主路径句子[5.00][10.00][BRAW_S02]救回的副说话人[12.00]",
            "duration_sec": 60.0,
        }

        # 1. Decoupled VAD stores audio_quality in dedicated column while leaving acoustic_tags NULL
        #    so `acoustic_tags IS NOT NULL` watermarks and LIMIT queries remain unpolluted.
        res_vad = self.pipeline.process_pending_vad_batch(bridge, limit=4, analyze_acoustic=False)
        self.assertEqual(res_vad["speech"], 1)
        row = self.store.db.execute(
            "SELECT acoustic_status, acoustic_tags, audio_quality FROM audio_chunks WHERE chunk_id='chunk-1'"
        ).fetchone()
        self.assertEqual(row["acoustic_status"], "pending")
        self.assertIsNone(row["acoustic_tags"])
        self.assertEqual(json.loads(row["audio_quality"])["route"], "muffled_hf_shelf")
        self.assertEqual(audio_pipeline.query_acoustic_chunks(self.store.db, since_ts=now - 60.0), [])

        # 2. Async acoustic batch sets acoustic_tags WITHOUT clobbering audio_quality
        res_ac = self.pipeline.process_pending_acoustic_batch(bridge, limit=4)
        self.assertEqual(res_ac["tagged"], 1)
        row2 = self.store.db.execute(
            "SELECT acoustic_status, acoustic_tags, audio_quality FROM audio_chunks WHERE chunk_id='chunk-1'"
        ).fetchone()
        self.assertEqual(row2["acoustic_status"], "done")
        stored_ac = json.loads(row2["acoustic_tags"])
        self.assertEqual(stored_ac["engine"], "ast_audioset_coreml")
        self.assertNotIn("audio_quality", stored_ac)
        self.assertEqual(json.loads(row2["audio_quality"])["route"], "muffled_hf_shelf")

        # 3. aggregate_acoustic_tags and query_acoustic_chunks work cleanly
        agg = audio_pipeline.aggregate_acoustic_tags([stored_ac])
        self.assertIsNotNone(agg)
        self.assertEqual(agg["music_ratio"], 0.72)
        self.assertEqual(len(audio_pipeline.query_acoustic_chunks(self.store.db, since_ts=now - 60.0)), 1)

        # 4. End-to-end transcribe_window forwards source_kind, ast_music_ratio, and audio_triage_mode
        self.pipeline.update_settings({"audio_triage_mode": "surgical"})
        res_tx = self.pipeline.process_next_transcription_window(bridge, flush_immediately=True)
        self.assertIsNotNone(res_tx)
        self.assertEqual(res_tx["status"], "done")
        _, tx_kwargs = bridge.transcribe_window.call_args
        self.assertEqual(tx_kwargs["source_kind"], "earphone")
        self.assertAlmostEqual(tx_kwargs["ast_music_ratio"], 0.72)
        self.assertEqual(tx_kwargs["audio_triage_mode"], "surgical")

    def test_braw_speaker_tag_namespace_matches_voiceprint_half_key_contract(self) -> None:
        self.assertEqual(_cluster_half_key("S01"), "B1")
        self.assertEqual(_cluster_half_key("B2_S01"), "B2")
        self.assertEqual(_cluster_half_key("BRAW_S01"), "BRAW")
        self.assertEqual(_cluster_half_key("BRAW_S02"), "BRAW")
        self.assertEqual(_cluster_half_key("BRAW_B2_S01"), "BRAW_B2")


if __name__ == "__main__":
    unittest.main()

"""Unit tests for Mac backend four-language (zh-Hans, en, ja, ko) propagation and prompt adaptation."""
from __future__ import annotations

import asyncio
import json
import os
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
for subdir in ("Apps/MacApp/Context", "Apps/MacApp/Runtime", "Apps/MacApp/Access"):
    p = str(ROOT / subdir)
    if p not in sys.path:
        sys.path.insert(0, p)

import app_language
import audio_pipeline
import daily_review
import interest_reading
import memory_review
import morning_briefing
import push_notifications
import recording_summary
import superagent_gateway
import timeline_events
import weekly_wrapped
from backends.agy import triage as agy_triage


class AppLanguageTests(unittest.TestCase):
    def test_normalize_and_precedence(self) -> None:
        self.assertEqual(app_language.normalize_app_language("zh-Hans-CN"), "zh-Hans")
        self.assertEqual(app_language.normalize_app_language("zh_TW"), "zh-Hans")
        self.assertEqual(app_language.normalize_app_language("en_US"), "en")
        self.assertEqual(app_language.normalize_app_language("ja-JP"), "ja")
        self.assertEqual(app_language.normalize_app_language("ko-KR"), "ko")
        self.assertIsNone(app_language.normalize_app_language("fr-FR"))
        self.assertIsNone(app_language.normalize_app_language(""))

        with tempfile.TemporaryDirectory() as tmp:
            data = Path(tmp)
            with patch.dict(os.environ, {}, clear=False):
                os.environ.pop("MOMO_APP_LANGUAGE", None)
                self.assertEqual(app_language.resolve_app_language(data_dir=data), "zh-Hans")

            with patch.dict(os.environ, {"MOMO_APP_LANGUAGE": "ja"}, clear=False):
                self.assertEqual(app_language.resolve_app_language(data_dir=data), "ja")
                app_language.record_app_language(data, "ko-KR")
                self.assertEqual(app_language.resolve_app_language(data_dir=data), "ko")
                # Explicit override wins over disk and env
                self.assertEqual(app_language.resolve_app_language("en-GB", data_dir=data), "en")
                # Repeated write of same value stays valid and consistent
                self.assertEqual(app_language.record_app_language(data, "ko"), "ko")
                self.assertEqual(app_language.resolve_app_language(data_dir=data), "ko")

    def test_cross_process_overwrite_and_deletion_invalidate_cache(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            data = Path(tmp)
            lang_file = data / "runtime" / "app-language.txt"
            app_language.record_app_language(data, "ja")
            self.assertEqual(app_language.resolve_app_language(data_dir=data), "ja")

            # Simulate another process replacing app-language.txt with a new inode/value
            tmp_other = lang_file.with_name("other.tmp")
            tmp_other.write_text("en\n", encoding="utf-8")
            os.replace(tmp_other, lang_file)
            self.assertEqual(app_language.resolve_app_language(data_dir=data), "en")

            # Recording the previously cached value ("ja") must overwrite disk because stat sig changed
            app_language.record_app_language(data, "ja")
            self.assertEqual(lang_file.read_text(encoding="utf-8").strip(), "ja")

            # Deleting the file externally invalidates cache on both resolve and record
            lang_file.unlink()
            with patch.dict(os.environ, {"MOMO_APP_LANGUAGE": "ko"}, clear=False):
                self.assertEqual(app_language.resolve_app_language(data_dir=data), "ko")
            app_language.record_app_language(data, "ja")
            self.assertTrue(lang_file.is_file())
            self.assertEqual(lang_file.read_text(encoding="utf-8").strip(), "ja")

    def test_sync_launch_language_tracks_mac_switch_and_preserves_client_override(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            data = Path(tmp)
            # First launch in English sets both marker and app-language.txt
            app_language.sync_launch_language(data, "en")
            self.assertEqual(app_language.resolve_app_language(data_dir=data), "en")

            # User chats from Japanese iPhone -> interactive override persisted
            app_language.record_app_language(data, "ja")
            self.assertEqual(app_language.resolve_app_language(data_dir=data), "ja")

            # Mac restarts still in English -> preserves Japanese interactive override
            app_language.sync_launch_language(data, "en")
            self.assertEqual(app_language.resolve_app_language(data_dir=data), "ja")

            # User switches Mac system language to Korean and restarts -> updates app-language.txt
            app_language.sync_launch_language(data, "ko")
            self.assertEqual(app_language.resolve_app_language(data_dir=data), "ko")

    def test_record_interactive_language_ignores_prefetch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            data = Path(tmp)
            gw = superagent_gateway.SuperAgentGateway.__new__(superagent_gateway.SuperAgentGateway)
            gw.data = data

            class FakeRequest:
                def __init__(self, headers):
                    self.headers = headers

            gw._record_interactive_language(FakeRequest({"X-MoMo-Language": "ja", "X-MoMo-Prefetch": "1"}))
            self.assertFalse((data / "runtime" / "app-language.txt").exists())

            gw._record_interactive_language(FakeRequest({"X-MoMo-Language": "ko"}))
            self.assertEqual(app_language.resolve_app_language(data_dir=data), "ko")

    def test_access_and_rtc_header_allowlists_include_language(self) -> None:
        import access_server
        import relay_access
        import rtc_transport

        access_src = Path(access_server.__file__).read_text(encoding="utf-8")
        self.assertIn("'X-MoMo-Language'", access_src)
        # Verify stream() forwards X-MoMo-Language as well as non-streaming proxy
        stream_idx = access_src.index("async def stream(")
        self.assertIn("X-MoMo-Language", access_src[stream_idx : stream_idx + 400])

        relay_src = Path(relay_access.__file__).read_text(encoding="utf-8")
        self.assertIn("'x-momo-language'", relay_src)

        # WebRTC forwarder accepts X-MoMo-Language and still rejects unknown headers
        rtc_src = Path(rtc_transport.__file__).read_text(encoding="utf-8")
        self.assertIn("'X-MoMo-Language'", rtc_src)
        peer = rtc_transport.Peer.__new__(rtc_transport.Peer)
        sent: list[dict] = []
        upstream_seen: list[dict] = []

        async def fake_send(val):
            sent.append(val)

        class FakeUpstreamResp:
            status = 200
            content_type = "application/json"
            headers: dict[str, str] = {}
            class FakeContent:
                async def iter_chunked(self, _n):
                    yield b"{}"
            content = FakeContent()
            async def __aenter__(self): return self
            async def __aexit__(self, *args): return False

        class FakeOwner:
            class FakeService:
                class FakeTunnel:
                    enabled = True
                class FakeStore:
                    @staticmethod
                    def authorized(_):
                        return True
                    @staticmethod
                    def device_id(_):
                        return "dev-1"
                tunnel = FakeTunnel()
                store = FakeStore()
                async def upstream(self, method, target, body, context, headers, streaming=False):
                    upstream_seen.append(dict(headers))
                    return FakeUpstreamResp()
            service = FakeService()

        peer.owner = FakeOwner()
        peer.token = "tok"
        peer.requests = {}
        peer.send = fake_send

        # Allowed X-MoMo-Language header passes validation and reaches upstream
        asyncio.run(
            peer.forward(
                "req-ok",
                {"method": "GET", "path": "/momo/v1/conversation", "headers": {"X-MoMo-Language": "ja"}, "body": ""},
            )
        )
        self.assertEqual(sent[0]["kind"], "head")
        self.assertEqual(sent[0]["status"], 200)
        self.assertEqual(upstream_seen[-1].get("X-MoMo-Language"), "ja")

        # Unknown header rejected
        asyncio.run(
            peer.forward(
                "req-bad",
                {"method": "GET", "path": "/momo/v1/conversation", "headers": {"X-Unknown-Header": "1"}, "body": ""},
            )
        )
        self.assertEqual(sent[-1]["kind"], "error")
        self.assertEqual(sent[-1]["id"], "req-bad")
        self.assertEqual(len(upstream_seen), 1)

    def test_morning_briefing_headings_and_directives(self) -> None:
        bundle = {
            "has_rich_context": True,
            "evidence_json": "[]",
            "pack": {"user_and_core_memory": {}},
        }
        zh_prompt = morning_briefing.build_morning_briefing_prompt("2026-12-24", bundle, language="zh-Hans")
        self.assertIn("## 留意", zh_prompt)
        self.assertNotIn("[Output Language Requirement]", zh_prompt)

        en_prompt = morning_briefing.build_morning_briefing_prompt("2026-12-24", bundle, language="en")
        self.assertIn("[Output Language Requirement]", en_prompt)
        self.assertIn("English", en_prompt)

        sample_json = json.dumps(
            {
                "candidates": [],
                "items": [
                    {
                        "headline": "Design review overlaps with flight check-in",
                        "detail": "Check-in closes 45 minutes before the meeting ends.",
                        "evidence": "Calendar + flight email",
                    }
                ],
            }
        )
        en_json_norm = morning_briefing.normalize_generated_briefing("2026-12-24", sample_json, language="en")
        self.assertIn("# Morning Briefing · 2026-12-24", en_json_norm)
        self.assertIn("## Worth Noting", en_json_norm)
        self.assertIn("> Evidence: Calendar + flight email", en_json_norm)

        ja_norm = morning_briefing.normalize_generated_briefing("2026-12-24", "```markdown\n## 留意点\n元気\n```", language="ja")
        self.assertTrue(ja_norm.startswith("# 朝のブリーフィング · 2026-12-24\n\n## 留意点"))

        ko_norm = morning_briefing.normalize_generated_briefing("2026-12-24", "# 아침 브리핑 · 2026-12-24\n\n내용", language="ko")
        self.assertTrue(ko_norm.startswith("# 아침 브리핑 · 2026-12-24\n\n내용"))

    def test_weekly_wrapped_interest_reading_and_memory_review_directives(self) -> None:
        facts = {"window": {"label": "12/18–12/24"}}
        self.assertNotIn("[Output Language Requirement]", weekly_wrapped.build_weekly_wrapped_prompt(facts, language="zh-Hans"))
        ja_wrapped = weekly_wrapped.build_weekly_wrapped_prompt(facts, language="ja")
        self.assertIn("[Output Language Requirement]", ja_wrapped)
        self.assertIn("Japanese", ja_wrapped)

        ctx = {"day": "2026-12-24", "interest_pack": {}, "feedback_block": "", "ledger_block": ""}
        zh_sys, _ = interest_reading.build_interest_reading_prompt(ctx, language="zh-Hans")
        self.assertNotIn("[Output Language Requirement]", zh_sys)
        ko_sys, _ = interest_reading.build_interest_reading_prompt(ctx, language="ko")
        self.assertIn("[Output Language Requirement]", ko_sys)
        self.assertIn("Korean", ko_sys)

        job = {"kind": "chat", "input": "{}"}
        self.assertNotIn("[Output Language Requirement]", memory_review.prompt(job, language="zh-Hans"))
        en_mem = memory_review.prompt(job, language="en")
        self.assertIn("[Output Language Requirement]", en_mem)
        self.assertIn("English", en_mem)
        self.assertIn("## Rhythm & Energy", en_mem)

        # format_briefing_chat_message strips 4-language card/suggestion sections
        briefing_md = (
            "# Morning Briefing · 2026-12-24\n\n"
            "## Rhythm & Energy\nFeeling rested.\n\n"
            "## Card: Follow up\nDrop this card body.\n\n"
            "## カード：確認\nDrop JA card.\n\n"
            "## 카드: 확인\nDrop KO card.\n"
        )
        formatted = memory_review.format_briefing_chat_message(briefing_md)
        self.assertIn("Feeling rested.", formatted)
        self.assertNotIn("Drop this card body.", formatted)
        self.assertNotIn("Drop JA card.", formatted)
        self.assertNotIn("Drop KO card.", formatted)

    def test_sibling_prompt_directives_and_accept_language(self) -> None:
        # recording_summary
        rec_job = {"stage": 0, "part": 0, "parts": json.dumps(["hello world"])}
        self.assertNotIn("[Output Language Requirement]", recording_summary.prompt(rec_job, language="zh-Hans"))
        ja_rec = recording_summary.prompt(rec_job, language="ja")
        self.assertIn("[Output Language Requirement]", ja_rec)
        self.assertIn("Japanese", ja_rec)

        # timeline_events chapters
        ev_job = {"input_json": json.dumps({"chapter_events": []})}
        self.assertNotIn("[Output Language Requirement]", timeline_events._refinement_prompt(ev_job, language="zh-Hans"))
        en_ev = timeline_events._refinement_prompt(ev_job, language="en")
        self.assertIn("[Output Language Requirement]", en_ev)
        self.assertIn("English", en_ev)

        # today_todos prompt & cache hash
        zh_todo_p = interest_reading.build_today_todos_prompt("2026-12-24", {}, language="zh-Hans")
        self.assertNotIn("[Output Language Requirement]", zh_todo_p)
        ko_todo_p = interest_reading.build_today_todos_prompt("2026-12-24", {}, language="ko")
        self.assertIn("[Output Language Requirement]", ko_todo_p)
        self.assertIn("Korean", ko_todo_p)

        h_default = interest_reading._compute_today_todos_evidence_sha256(
            "2026-12-24", {}, dismissed_or_done=[], active_carried_todos=[], prior_auto_candidates=[], feedback_block=""
        )
        h_zh = interest_reading._compute_today_todos_evidence_sha256(
            "2026-12-24", {}, dismissed_or_done=[], active_carried_todos=[], prior_auto_candidates=[], feedback_block="", language="zh-Hans"
        )
        h_en = interest_reading._compute_today_todos_evidence_sha256(
            "2026-12-24", {}, dismissed_or_done=[], active_carried_todos=[], prior_auto_candidates=[], feedback_block="", language="en"
        )
        self.assertEqual(h_default, h_zh)
        self.assertNotEqual(h_zh, h_en)

        # proactive orchestrator prompt
        zh_triage = agy_triage.build_proactive_orchestrator_system_prompt(None, language="zh-Hans")
        self.assertNotIn("[Output Language Requirement]", zh_triage)
        ja_triage = agy_triage.build_proactive_orchestrator_system_prompt(None, language="ja")
        self.assertIn("[Output Language Requirement]", ja_triage)
        self.assertIn("Japanese", ja_triage)

        # daily_review.prompt propagates language directive
        with tempfile.TemporaryDirectory() as tmp_dr:
            dr_data = Path(tmp_dr)
            dr_db = sqlite3.connect(":memory:")
            dr_db.row_factory = sqlite3.Row
            dr_db.execute("CREATE TABLE daily_review_pages(review_id TEXT, page INTEGER, job_id TEXT, evidence TEXT, seen INTEGER)")
            dr_db.execute("INSERT INTO daily_review_pages VALUES('rev-1', 1, NULL, ?, 0)", (json.dumps({"cursor": 1}),))
            import contextlib
            class FakeDRStore:
                def __init__(self, conn, directory):
                    self.db = conn
                    self.directory = directory
                def write(self):
                    return contextlib.nullcontext()
            dr_store = FakeDRStore(dr_db, dr_data / "context")
            dr_job = {"id": "rev-1", "kind": "dream", "attempt": 0, "input": json.dumps({"daily": 1, "snapshot_id": "rev-1"})}
            import chat_feedback
            import life_pulse
            with patch.object(daily_review, "read_page", return_value={"has_more_batches": False}), \
                 patch.object(daily_review.review, "people_context", return_value={}), \
                 patch.object(life_pulse, "compute_proactive_engagement_feedback", return_value={}), \
                 patch.object(chat_feedback, "build_dream_feedback_digest", return_value={}), \
                 patch.object(daily_review, "_location_timeline_summary", return_value=None), \
                 patch.object(morning_briefing, "compute_health_rhythm_digest", return_value=None), \
                 patch.object(morning_briefing, "recent_recordings_digest", return_value=[]), \
                 patch.object(daily_review, "_acoustic_timeline_summary", return_value=None):
                dr_zh = daily_review.prompt(dr_store, dr_job, language="zh-Hans")
                dr_en = daily_review.prompt(dr_store, dr_job, language="en")
            self.assertNotIn("[Output Language Requirement]", dr_zh)
            self.assertIn("[Output Language Requirement]", dr_en)
            self.assertIn("English", dr_en)

        # Chat Router prompt hash stays stable across app-language switches (no warm session rollover thrash)
        from backends.agy.gateway import AgyGateway
        with tempfile.TemporaryDirectory() as tmp_gw:
            gw_data = Path(tmp_gw)
            gw = AgyGateway.__new__(AgyGateway)
            gw.data = gw_data
            gw._segmented_reply_enabled = False
            app_language.record_app_language(gw_data, "zh-Hans")
            h_router_zh = gw._chat_router_prompt_hash()
            app_language.record_app_language(gw_data, "ja")
            h_router_ja = gw._chat_router_prompt_hash()
            self.assertEqual(h_router_zh, h_router_ja)
            self.assertIn("Japanese", gw._build_main_chat_system_prompt(memory_snapshot="", language="ja"))
            self.assertIn("Simplified Chinese", app_language.session_language_switch_note("zh-Hans"))

        # _fetch_page_status_and_html uses explicit language for Accept-Language
        seen_headers: dict[str, str] = {}

        class FakeResp:
            status = 200
            headers = {"Content-Type": "text/html; charset=utf-8"}
            def __enter__(self): return self
            def __exit__(self, *args): return False
            def geturl(self): return "https://example.com/post"
            def read(self, _n): return b"<html></html>"

        def fake_urlopen(req, timeout=12.0):
            seen_headers.update(dict(req.header_items()))
            return FakeResp()

        with patch.object(interest_reading, "_is_resolved_public_host", return_value=True), \
             patch.object(interest_reading.urllib.request, "urlopen", side_effect=fake_urlopen):
            status, final_url, html = interest_reading._fetch_page_status_and_html(
                "https://example.com/post", language="ja"
            )
        self.assertEqual(status, 200)
        self.assertEqual(final_url, "https://example.com/post")
        self.assertIn("ja-JP", seen_headers.get("Accept-language", ""))

    def test_push_outbox_localized_fallback_preview(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            data = Path(tmp)
            app_language.record_app_language(data, "ja")
            db = sqlite3.connect(":memory:")
            db.row_factory = sqlite3.Row
            db.execute("CREATE TABLE reads(device TEXT PRIMARY KEY, through_seq INTEGER NOT NULL)")
            db.execute("CREATE TABLE messages(seq INTEGER PRIMARY KEY, role TEXT, source_session TEXT)")

            class FakeStore:
                def __init__(self, conn):
                    self.db = conn
                    self.identity = {"id": "conv-1"}

            conn_meta = {
                "instance_id": "11111111-1111-1111-1111-111111111111",
                "assistant_id": "22222222-2222-2222-2222-222222222222",
            }
            outbox = push_notifications.PushOutbox(
                FakeStore(db),
                conn_meta,
                data / "missing-devices.sqlite3",
                provider=None,
                data_dir=data,
            )
            outbox.emit("k-failed", "failed", run_id="run-1")
            row = db.execute("SELECT preview FROM push_events WHERE event_key='k-failed'").fetchone()
            self.assertEqual(row["preview"], "完了できなかったタスクがあります")

            # Explicit preview is preserved verbatim
            outbox.emit("k-final", "final", run_id="run-2", message={"id": "m1", "seq": 1, "content": "Custom text"})
            row2 = db.execute("SELECT preview FROM push_events WHERE event_key='k-final'").fetchone()
            self.assertEqual(row2["preview"], "Custom text")

            # zh-Hans leaves preview None so gateway uses its default copy
            app_language.record_app_language(data, "zh-Hans")
            outbox.emit("k-zh", "needs_input", run_id="run-3", control_id="c1", generation=1)
            row3 = db.execute("SELECT preview FROM push_events WHERE event_key='k-zh'").fetchone()
            self.assertIsNone(row3["preview"])

    def test_dictate_audio_and_bridge_payload_language_hint(self) -> None:
        captured: dict = {}

        class FakeBridge:
            def dictate(self, audio_path, hotwords=None, language_hint=None):
                captured["hotwords"] = hotwords
                captured["language_hint"] = language_hint
                return {"text": "こんにちは", "duration_sec": 1.0, "elapsed_sec": 0.2}

        class FakeVoiceprints:
            def build_hotwords(self, custom):
                return list(custom)

        pipeline = audio_pipeline.AudioPipeline.__new__(audio_pipeline.AudioPipeline)
        pipeline._voiceprints = FakeVoiceprints()
        pipeline.read_settings = lambda: {"language_hint": "日本語", "custom_hotwords": ["MoMo"]}

        result = pipeline.dictate_audio(FakeBridge(), audio_bytes=b"1234", filename="voice.m4a")
        self.assertEqual(result["text"], "こんにちは")
        self.assertEqual(captured["language_hint"], "日本語")
        self.assertEqual(captured["hotwords"], ["MoMo"])

        # Verify MacSpeechBridgeClient.dictate payload includes language_hint iff non-empty
        bridge = audio_pipeline.MacSpeechBridgeClient.__new__(audio_pipeline.MacSpeechBridgeClient)
        sent_payloads: list[dict] = []
        bridge._call = lambda method, path, payload, timeout=120.0: sent_payloads.append(payload) or {"text": ""}

        bridge.dictate("/tmp/a.m4a", hotwords=["MoMo"], language_hint=None)
        self.assertNotIn("language_hint", sent_payloads[-1])

        bridge.dictate("/tmp/a.m4a", hotwords=["MoMo"], language_hint="日本語")
        self.assertEqual(sent_payloads[-1]["language_hint"], "日本語")


if __name__ == "__main__":
    unittest.main()

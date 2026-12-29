"""Comprehensive tests for Mac Screen Stream ingestor, privacy firewall, keyframes, episodes, and HTTP routes."""
from __future__ import annotations

import base64
from contextlib import closing
import json
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest
from urllib.request import Request, urlopen

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Apps/MacApp/Context"))
sys.path.insert(0, str(ROOT / "Apps/MacApp/Runtime"))

from context_server import ContextService  # noqa: E402
from context_store import ContextStore  # noqa: E402
from episode_builder import build_episodes  # noqa: E402
from situational_context import read_situational_context  # noqa: E402
from stream_store import ALL_EGRESS_POLICIES, CLOUD_EGRESS_ALLOWED, StreamEventWrite, StreamStore  # noqa: E402
from stream_tools import read_stream_event, search_streams  # noqa: E402
from streams.screen import (  # noqa: E402
    ScreenStreamIngestor,
    prune_screen_keyframes,
    redact_screen_secrets,
    save_screen_config,
)


class ScreenStreamTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.data = Path(self.tmp.name)
        self.ctx_dir = self.data / "context"
        self.ctx_dir.mkdir(parents=True, exist_ok=True)
        self.store = StreamStore(self.ctx_dir)
        self.ingestor = ScreenStreamIngestor(self.data)

    def tearDown(self) -> None:
        self.store.close()
        self.tmp.cleanup()

    def test_secret_redaction_scrubs_keys_tokens_jwt_pem_luhn_card_and_otp(self) -> None:
        sample = "\n".join([
            "OPENAI_API_KEY=sk-proj-abcdefghijklmnopqrstuvwxyz123456",
            "GH=ghp_1234567890abcdefghij1234567890",
            "AWS=AKIAIOSFODNN7EXAMPLE",
            "JWT=eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U",
            "-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEAtoken\n-----END RSA PRIVATE KEY-----",
            "您的验证码：482910，5分钟内有效",
            "Verification code: 993821",
            "Card: 4532-0151-1283-0366",
            "OrderNo: 1234567890123456",  # Fails Luhn check -> must stay intact
        ])
        cleaned, count = redact_screen_secrets(sample)
        self.assertGreaterEqual(count, 8)
        self.assertNotIn("sk-proj-", cleaned)
        self.assertNotIn("ghp_123456", cleaned)
        self.assertNotIn("AKIAIOSFODNN7EXAMPLE", cleaned)
        self.assertNotIn("eyJhbGciOiJIUzI1NiJ9", cleaned)
        self.assertNotIn("MIIEowIBAAKCAQEAtoken", cleaned)
        self.assertNotIn("482910", cleaned)
        self.assertNotIn("993821", cleaned)
        self.assertNotIn("4532-0151-1283-0366", cleaned)
        self.assertIn("[REDACTED_SECRET]", cleaned)
        self.assertIn("[REDACTED_OTP]", cleaned)
        self.assertIn("[REDACTED_CARD]", cleaned)
        self.assertIn("OrderNo: 1234567890123456", cleaned)

    def test_privacy_wall_blocks_password_managers_secure_input_incognito_and_excluded_apps(self) -> None:
        save_screen_config(self.data, {"enabled": True, "mode": "full", "excluded_apps": ["com.my.bank"]})
        base_ts = 1700100000.0
        cases = [
            {"app_bundle": "com.1password.1password", "app_name": "1Password", "window_title": "Vault", "ocr_text": "secret"},
            {"app_bundle": "com.apple.keychainaccess", "app_name": "Keychain", "window_title": "Login", "ocr_text": "secret"},
            {"app_bundle": "com.apple.Passwords", "app_name": "Passwords", "window_title": "All", "ocr_text": "secret"},
            {"app_bundle": "com.microsoft.VSCode", "app_name": "VSCode", "window_title": "main.py", "ocr_text": "pw", "secure_input": True},
            {"app_bundle": "com.google.Chrome", "app_name": "Chrome", "window_title": "银行 - 无痕式窗口", "ocr_text": "balance"},
            {"app_bundle": "com.my.bank", "app_name": "MyBank", "window_title": "Account", "ocr_text": "balance"},
        ]
        for idx, obs in enumerate(cases):
            res = self.ingestor.ingest_observation(self.store, {**obs, "captured_at": base_ts + idx * 5})
            self.assertFalse(res["accepted"], f"Expected blocked for {obs}")
        rows = self.store.query_window(start_at=0.0, end_at=base_ts + 1000.0, modalities=["screen"], egress_allowed=ALL_EGRESS_POLICIES)["events"]
        self.assertEqual(rows, [])

    def test_sliding_window_coalescing_dedupe_seal_and_brief_switch_guard(self) -> None:
        save_screen_config(self.data, {"enabled": True, "mode": "full"})
        t0 = 1700200000.0

        # Obs 1 in Cursor
        r1 = self.ingestor.ingest_observation(self.store, {
            "captured_at": t0,
            "app_bundle": "com.todesktop.230313mzl4w4u92",
            "app_name": "Cursor",
            "window_title": "stream_store.py — MoMo-Agent",
            "ocr_text": "def query_window():\n    return rows\nExplorer Sidebar Header",
        })
        self.assertTrue(r1["accepted"])
        seg1 = r1["event_id"]

        # Obs 2 in same window repeats sidebar line + adds one new line -> coalesces into SAME event without repeating sidebar!
        r2 = self.ingestor.ingest_observation(self.store, {
            "captured_at": t0 + 30.0,
            "app_bundle": "com.todesktop.230313mzl4w4u92",
            "app_name": "Cursor",
            "window_title": "stream_store.py — MoMo-Agent",
            "ocr_text": "Explorer Sidebar Header\ndef pull_since():\n    return delta",
        })
        self.assertEqual(r2["event_id"], seg1)

        # Brief 3-second switch to Finder even AFTER >8s idle in Cursor must NOT fragment seg1!
        r_brief = self.ingestor.ingest_observation(self.store, {
            "captured_at": t0 + 45.0,
            "app_bundle": "com.apple.finder",
            "app_name": "Finder",
            "window_title": "Downloads",
            "ocr_text": "invoice.pdf",
        })
        self.assertTrue(r_brief["accepted"])
        r_back = self.ingestor.ingest_observation(self.store, {
            "captured_at": t0 + 48.0,
            "app_bundle": "com.todesktop.230313mzl4w4u92",
            "app_name": "Cursor",
            "window_title": "stream_store.py — MoMo-Agent",
            "ocr_text": "def ack_cursor():\n    pass",
        })
        self.assertEqual(r_back["event_id"], seg1)

        # Sustained switch (>=8s dwell) to Chrome must coalesce all Chrome frames into ONE event and seal seg1.
        r_ch1 = self.ingestor.ingest_observation(self.store, {
            "captured_at": t0 + 52.0,
            "app_bundle": "com.google.Chrome",
            "app_name": "Chrome",
            "window_title": "GitHub PR",
            "url": "https://github.com/Miri-Labs/MoMo-Agent/pull/1",
            "ocr_text": "PR overview line 1",
        })
        r_ch2 = self.ingestor.ingest_observation(self.store, {
            "captured_at": t0 + 56.0,
            "app_bundle": "com.google.Chrome",
            "app_name": "Chrome",
            "window_title": "GitHub PR",
            "url": "https://github.com/Miri-Labs/MoMo-Agent/pull/1",
            "ocr_text": "PR overview line 2",
        })
        r_ch3 = self.ingestor.ingest_observation(self.store, {
            "captured_at": t0 + 62.0,
            "app_bundle": "com.google.Chrome",
            "app_name": "Chrome",
            "window_title": "GitHub PR",
            "url": "https://github.com/Miri-Labs/MoMo-Agent/pull/1",
            "ocr_text": "PR overview line 3",
        })
        self.assertEqual(r_ch1["event_id"], r_ch2["event_id"])
        self.assertEqual(r_ch2["event_id"], r_ch3["event_id"])
        ev1_sealed = self.store.read_event(seg1, egress_allowed=CLOUD_EGRESS_ALLOWED)
        self.assertTrue(ev1_sealed["boundary_complete"])

        # Exceeding 10-minute segment limit seals Chrome and opens a fresh event.
        r_seal = self.ingestor.ingest_observation(self.store, {
            "captured_at": t0 + 700.0,
            "app_bundle": "com.google.Chrome",
            "app_name": "Chrome",
            "window_title": "GitHub PR",
            "url": "https://github.com/Miri-Labs/MoMo-Agent/pull/1",
            "ocr_text": "new ten minute segment content",
        })
        self.assertNotEqual(r_seal["event_id"], r_ch1["event_id"])

        ev1 = self.store.read_event(seg1, egress_allowed=CLOUD_EGRESS_ALLOWED)
        self.assertIsNotNone(ev1)
        self.assertTrue(ev1["boundary_complete"])
        self.assertEqual(ev1["text"].count("Explorer Sidebar Header"), 1)
        self.assertIn("def pull_since", ev1["text"])
        self.assertIn("def ack_cursor", ev1["text"])

        # Idle flush seals the open second segment after >180s silence.
        sealed = self.ingestor.flush_idle(self.store, now=t0 + 950.0)
        self.assertGreaterEqual(sealed, 1)
        ev2 = self.store.read_event(r_seal["event_id"], egress_allowed=CLOUD_EGRESS_ALLOWED)
        self.assertTrue(ev2["boundary_complete"])

    def test_keyframe_retention_lru_pruning_explicit_read_and_wechat_local_only(self) -> None:
        save_screen_config(self.data, {"enabled": True, "mode": "full", "keyframe_retention_hours": 24, "keyframe_max_mb": 1})
        frames_dir = self.data / "screen_frames" / "2026-12-29"
        frames_dir.mkdir(parents=True, exist_ok=True)

        now = time.time()
        old_f = frames_dir / "old.jpg"
        mid_f = frames_dir / "mid.jpg"
        new_f = frames_dir / "new.jpg"
        old_f.write_bytes(b"\xff\xd8\xff" + b"A" * 1024)
        mid_f.write_bytes(b"\xff\xd8\xff" + b"B" * (700 * 1024))
        new_f.write_bytes(b"\xff\xd8\xff" + b"C" * (700 * 1024))
        os.utime(old_f, (now - 90000, now - 90000))
        os.utime(mid_f, (now - 120, now - 120))
        os.utime(new_f, (now - 10, now - 10))

        # Prune with 24h & 1 MB cap -> old expired removed AND mid LRU-evicted, leaving only new.jpg.
        stats = prune_screen_keyframes(self.data, retention_hours=24, max_mb=1, now=now)
        self.assertGreaterEqual(stats["deleted"], 2)
        self.assertFalse(old_f.exists())
        self.assertFalse(mid_f.exists())
        self.assertTrue(new_f.exists())

        # Ingest a Cursor event referencing new.jpg AND a WeChat event (local_only by default).
        r_cursor = self.ingestor.ingest_observation(self.store, {
            "captured_at": now - 5,
            "app_bundle": "com.todesktop.230313mzl4w4u92",
            "app_name": "Cursor",
            "window_title": "design.md",
            "ocr_text": "架构图评审要点",
            "keyframe_ref": "2026-12-29/new.jpg",
        })
        r_wechat = self.ingestor.ingest_observation(self.store, {
            "captured_at": now - 2,
            "app_bundle": "com.tencent.xinWeChat",
            "app_name": "微信",
            "window_title": "家庭群",
            "ocr_text": "晚上回家吃饭",
        })
        self.assertTrue(r_cursor["accepted"])
        self.assertTrue(r_wechat["accepted"])
        self.assertEqual(r_wechat["egress_policy"], "local_only")

        # Default read_stream_event MUST NOT include keyframes; explicit include_keyframes=True attaches base64 JPEG!
        plain = read_stream_event(self.data, id=r_cursor["event_id"])
        self.assertNotIn("keyframes", plain)
        with_kf = read_stream_event(self.data, id=r_cursor["event_id"], include_keyframes=True)
        self.assertEqual(len(with_kf["keyframes"]), 1)
        self.assertEqual(with_kf["keyframes"][0]["mime_type"], "image/jpeg")
        self.assertTrue(base64.b64decode(with_kf["keyframes"][0]["data_base64"]).startswith(b"\xff\xd8\xff"))

        # WeChat local_only event must be hidden from cloud search/query, visible only when ALL_EGRESS_POLICIES!
        cloud_search = search_streams(self.data, query="回家吃饭", modalities=["screen"])
        self.assertEqual(cloud_search["matches"], [])
        local_search = search_streams(
            self.data,
            query="回家吃饭",
            modalities=["screen"],
            egress_allowed=ALL_EGRESS_POLICIES,
        )
        self.assertEqual(len(local_search["matches"]), 1)

        # Switching retention_hours=0 immediately wipes all keyframes on disk!
        cfg = save_screen_config(self.data, {"keyframe_retention_hours": 0})
        self.assertEqual(cfg["keyframe_retention_hours"], 0)
        self.assertFalse(new_f.exists())

    def test_situational_context_and_episode_builder_integrate_screen_stream(self) -> None:
        save_screen_config(self.data, {"enabled": True, "mode": "full"})
        now = 1700300000.0
        self.ingestor.ingest_observation(self.store, {
            "captured_at": now - 120,
            "app_bundle": "com.todesktop.230313mzl4w4u92",
            "app_name": "Cursor",
            "window_title": "episode_builder.py",
            "ocr_text": "正在调试多流聚合 Episode Builder",
        })
        self.store.upsert_events([
            StreamEventWrite(
                id="audio:ep:1",
                modality="audio",
                channel="mac_mic",
                start_at=now - 180,
                end_at=now - 60,
                boundary_complete=True,
                title="架构对齐",
                text="[我] 屏幕流和录音按时间轴聚合成 Episode",
                actors=({"name": "我", "role": "owner"}, {"name": "林青", "role": "contact"}),
                origin_ref="momoagent://recording/ep1",
                trust_level="observed_ambient",
                egress_policy="cloud_ok",
                routing_flags=frozenset({"search", "dream"}),
            ),
            StreamEventWrite(
                id="calendar:ep:1",
                modality="calendar",
                channel="phone_calendar",
                start_at=now - 300,
                end_at=now + 1500,
                boundary_complete=True,
                title="架构设计评审",
                text="架构设计评审会议",
                origin_ref="momoagent://phone/calendar/ep1",
                trust_level="self_authored",
                egress_policy="cloud_ok",
                routing_flags=frozenset({"search", "situational"}),
            ),
            StreamEventWrite(
                id="location:ep:1",
                modality="location",
                channel="phone_visits",
                start_at=now - 600,
                end_at=now + 600,
                boundary_complete=True,
                title="公司办公室",
                text="停留于 公司办公室",
                facets={"place_name": "公司办公室"},
                origin_ref="momoagent://phone/visits/ep1",
                trust_level="observed_ambient",
                egress_policy="cloud_ok",
                routing_flags=frozenset({"search", "situational"}),
            ),
        ])

        # Situational context includes recent_screen + concise_summary screen mention.
        with closing(ContextStore(self.ctx_dir)) as cs:
            sit = read_situational_context(cs, data_dir=self.data, now=now)
        self.assertIn("recent_screen", sit)
        self.assertEqual(sit["recent_screen"]["active_app"], "Cursor")
        self.assertIn("屏幕 Cursor", sit["concise_summary"])

        # Episode builder fuses all 4 overlapping modalities into 1 Episode!
        ep_bundle = build_episodes(self.data, start_at=now - 900, end_at=now + 1800, egress_allowed=CLOUD_EGRESS_ALLOWED)
        episodes = ep_bundle["episodes"]
        self.assertEqual(len(episodes), 1)
        ep = episodes[0]
        self.assertTrue({"screen", "audio", "calendar", "location"}.issubset(set(ep["modalities"])))
        self.assertIn("架构设计评审", ep["title"])
        self.assertEqual(ep["tracks"]["location"][0]["title"], "公司办公室")
        self.assertEqual(ep["tracks"]["screen"][0]["facets"]["app_name"], "Cursor")

    def test_context_server_screen_and_stream_http_endpoints(self) -> None:
        import urllib.request
        import uuid

        key = "test-secret-key"
        (self.data / "api-key").write_text(key, encoding="utf-8")
        service = ContextService(self.data, {"data_url": "http://127.0.0.1:0", "workspace_id": str(uuid.uuid4())})
        service.threads[0].start()
        port = service.server.server_port
        base = f"http://127.0.0.1:{port}"
        headers = {"Authorization": f"Bearer {key}", "Content-Type": "application/json"}
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

        def _req(method: str, path: str, body: dict | None = None) -> dict:
            data = json.dumps(body).encode("utf-8") if body is not None else None
            req = Request(base + path, data=data, headers=headers, method=method)
            with opener.open(req, timeout=5) as resp:
                return json.loads(resp.read().decode("utf-8"))

        try:
            cfg0 = _req("GET", "/v1/streams/screen/config")
            self.assertFalse(cfg0["enabled"])

            cfg1 = _req("POST", "/v1/streams/screen/config", {"enabled": True, "mode": "full"})
            self.assertTrue(cfg1["enabled"])

            obs_res = _req("POST", "/v1/streams/screen/observations", {
                "captured_at": 1700400000.0,
                "app_bundle": "com.apple.dt.Xcode",
                "app_name": "Xcode",
                "window_title": "DesktopScreenObserver.swift",
                "ocr_text": "struct DesktopScreenConfig: Codable",
            })
            self.assertTrue(obs_res["accepted"])

            flush_res = _req("POST", "/v1/streams/screen/flush", {"force": True})
            self.assertGreaterEqual(flush_res["flushed"], 1)

            # Seed a non-screen event so `?modalities=screen` filter is falsifiably tested.
            self.store.upsert_events([
                StreamEventWrite(
                    id="chat:http-control:1",
                    modality="chat",
                    channel="momo_chat",
                    start_at=1700400010.0,
                    end_at=1700400010.0,
                    boundary_complete=True,
                    title="控制组消息",
                    text="用于验证 modalities 过滤",
                    origin_ref="momoagent://chat/http-control-1",
                    trust_level="user_explicit",
                    egress_policy="cloud_ok",
                    routing_flags=frozenset({"search"}),
                )
            ])

            q_res = _req("GET", "/v1/streams/query?start=1700390000&end=1700410000&modalities=screen")
            self.assertEqual(len(q_res["items"]), 1)
            self.assertEqual(q_res["items"][0]["modality"], "screen")

            ep_res = _req("GET", "/v1/streams/episodes?start=1700390000&end=1700410000")
            self.assertEqual(len(ep_res["episodes"]), 1)
            self.assertIn("screen", ep_res["episodes"][0]["modalities"])

            # Fresh (<24h) keyframe MUST be deleted when prune explicitly sends retention_hours=0, max_mb=0.
            fresh_dir = self.data / "screen_frames" / "2026-12-29"
            fresh_dir.mkdir(parents=True, exist_ok=True)
            fresh_kf = fresh_dir / "fresh.jpg"
            fresh_kf.write_bytes(b"\xff\xd8\xff" + b"X" * 512)
            prune_res = _req("POST", "/v1/streams/screen/prune", {"retention_hours": 0, "max_mb": 0})
            self.assertGreaterEqual(prune_res["deleted"], 1)
            self.assertFalse(fresh_kf.exists())
        finally:
            service.stopped.set()
            service.server.shutdown()
            service.server.server_close()


if __name__ == "__main__":
    unittest.main()

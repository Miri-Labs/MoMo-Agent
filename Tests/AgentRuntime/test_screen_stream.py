"""Comprehensive tests for Mac Screen Stream ingestor, privacy firewall, keyframes, and HTTP routes."""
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
            "Card: 4532-0151-1283-0366 next",
            "Amex: 3782 822463 10005 ok",
            "OrderNo: 1234567890123456",  # Fails Luhn check -> must stay intact
        ])
        cleaned, count = redact_screen_secrets(sample)
        self.assertGreaterEqual(count, 9)
        self.assertNotIn("sk-proj-", cleaned)
        self.assertNotIn("ghp_123456", cleaned)
        self.assertNotIn("AKIAIOSFODNN7EXAMPLE", cleaned)
        self.assertNotIn("eyJhbGciOiJIUzI1NiJ9", cleaned)
        self.assertNotIn("MIIEowIBAAKCAQEAtoken", cleaned)
        self.assertNotIn("482910", cleaned)
        self.assertNotIn("993821", cleaned)
        self.assertNotIn("4532-0151-1283-0366", cleaned)
        self.assertNotIn("3782 822463 10005", cleaned)
        self.assertIn("[REDACTED_SECRET]", cleaned)
        self.assertIn("[REDACTED_OTP]", cleaned)
        self.assertIn("[REDACTED_CARD] next", cleaned)
        self.assertIn("[REDACTED_CARD] ok", cleaned)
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

    def test_sliding_window_coalescing_dedupe_switch_seal_and_idle_flush(self) -> None:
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

        # Obs 2 in same window repeats sidebar line + adds new line -> coalesces without repeating sidebar.
        r2 = self.ingestor.ingest_observation(self.store, {
            "captured_at": t0 + 30.0,
            "app_bundle": "com.todesktop.230313mzl4w4u92",
            "app_name": "Cursor",
            "window_title": "stream_store.py — MoMo-Agent",
            "ocr_text": "Explorer Sidebar Header\ndef pull_since():\n    return delta",
        })
        self.assertEqual(r2["event_id"], seg1)

        # Debounced switch to Chrome seals seg1 and coalesces all Chrome frames into ONE new segment.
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
        self.assertNotEqual(r_ch1["event_id"], seg1)
        self.assertEqual(r_ch1["event_id"], r_ch2["event_id"])
        ev1 = self.store.read_event(seg1, egress_allowed=CLOUD_EGRESS_ALLOWED)
        self.assertTrue(ev1["boundary_complete"])
        self.assertEqual(ev1["text"].count("Explorer Sidebar Header"), 1)
        self.assertIn("def pull_since", ev1["text"])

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
        self.assertTrue(self.store.read_event(r_ch1["event_id"], egress_allowed=CLOUD_EGRESS_ALLOWED)["boundary_complete"])

        # Idle flush seals the open segment after >180s silence.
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

        # Ingest a Cursor event referencing new.jpg, then a second frame without a keyframe (capture_mode must stay ocr_and_keyframe).
        r_cursor = self.ingestor.ingest_observation(self.store, {
            "captured_at": now - 5,
            "app_bundle": "com.todesktop.230313mzl4w4u92",
            "app_name": "Cursor",
            "window_title": "design.md",
            "ocr_text": "架构图评审要点",
            "keyframe_ref": "2026-12-29/new.jpg",
        })
        r_cursor2 = self.ingestor.ingest_observation(self.store, {
            "captured_at": now - 4,
            "app_bundle": "com.todesktop.230313mzl4w4u92",
            "app_name": "Cursor",
            "window_title": "design.md",
            "ocr_text": "补充段落二",
        })
        self.assertEqual(r_cursor["event_id"], r_cursor2["event_id"])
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
        self.assertEqual(plain["facets"]["capture_mode"], "ocr_and_keyframe")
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

        # Disabled observation with an orphan keyframe_ref must unlink that file immediately.
        save_screen_config(self.data, {"enabled": False, "keyframe_retention_hours": 24})
        orphan_dir = self.data / "screen_frames" / "2026-12-29"
        orphan_dir.mkdir(parents=True, exist_ok=True)
        orphan = orphan_dir / "orphan.jpg"
        orphan.write_bytes(b"\xff\xd8\xff" + b"Z" * 256)
        dis = self.ingestor.ingest_observation(self.store, {
            "captured_at": now,
            "app_bundle": "com.todesktop.230313mzl4w4u92",
            "app_name": "Cursor",
            "window_title": "design.md",
            "keyframe_ref": "2026-12-29/orphan.jpg",
        })
        self.assertFalse(dis["accepted"])
        self.assertEqual(dis["reason"], "disabled")
        self.assertFalse(orphan.exists())

    def test_situational_context_integrates_screen_stream(self) -> None:
        save_screen_config(self.data, {"enabled": True, "mode": "full"})
        now = 1700300000.0
        self.ingestor.ingest_observation(self.store, {
            "captured_at": now - 120,
            "app_bundle": "com.todesktop.230313mzl4w4u92",
            "app_name": "Cursor",
            "window_title": "stream_store.py",
            "ocr_text": "正在调试统一媒介流",
        })
        # Situational context includes recent_screen + concise_summary screen mention.
        with closing(ContextStore(self.ctx_dir)) as cs:
            sit = read_situational_context(cs, data_dir=self.data, now=now)
        self.assertIn("recent_screen", sit)
        self.assertEqual(sit["recent_screen"]["active_app"], "Cursor")
        self.assertIn("屏幕 Cursor", sit["concise_summary"])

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

    def test_keyframe_multimodal_mcp_and_text_transports(self) -> None:
        """MCP layers must emit real image blocks (never truncated base64 text); CLI/DSH/illustration text bridges must strip base64 and keep path."""
        import asyncio
        import subprocess
        import urllib.request
        from backends.agy.mcp_bridge import EphemeralMcpHttpServer, MOMO_MCP_TOOL_SPECS, _mcp_tool_result_reply
        from life_illustration_generator import CodexIllustrationGenerator
        from superagent_gateway import SuperAgentGateway

        save_screen_config(self.data, {"enabled": True, "mode": "full", "keyframe_retention_hours": 24})
        frames_dir = self.data / "screen_frames" / "2026-12-30"
        frames_dir.mkdir(parents=True, exist_ok=True)
        # >36 KB raw -> >48 KB base64, well beyond the 32,000-char MCP text cap!
        raw_jpeg = b"\xff\xd8\xff" + (b"M" * 40_000)
        kf_path = frames_dir / "big.jpg"
        kf_path.write_bytes(raw_jpeg)
        expected_b64 = base64.b64encode(raw_jpeg).decode("ascii")

        obs = self.ingestor.ingest_observation(self.store, {
            "captured_at": 1700500000.0,
            "app_bundle": "com.todesktop.230313mzl4w4u92",
            "app_name": "Cursor",
            "window_title": "architecture.md",
            "ocr_text": "图表预览页",
            "keyframe_ref": "2026-12-30/big.jpg",
        })
        self.assertTrue(obs["accepted"])
        event_id = obs["event_id"]

        # Also store a local_only WeChat screen event to verify cloud tool runners cannot override egress_allowed.
        wechat_obs = self.ingestor.ingest_observation(self.store, {
            "captured_at": 1700500060.0,
            "app_bundle": "com.tencent.xinWeChat",
            "app_name": "WeChat",
            "window_title": "私密聊天",
            "ocr_text": "私密财务数字 998877",
        })
        self.assertTrue(wechat_obs["accepted"])
        wechat_event_id = wechat_obs["event_id"]

        # 1. Core read_stream_event returns both path and data_base64.
        raw_res = read_stream_event(self.data, id=event_id, include_keyframes=True)
        self.assertEqual(len(raw_res["keyframes"]), 1)
        self.assertEqual(Path(raw_res["keyframes"][0]["path"]).resolve(), kf_path.resolve())
        self.assertEqual(raw_res["keyframes"][0]["data_base64"], expected_b64)

        # 2. AGY HTTP MCP reply & live EphemeralMcpHttpServer round-trip emit clean JSON text + untruncated image block.
        reply = _mcp_tool_result_reply(1, raw_res)
        blocks = reply["result"]["content"]
        self.assertEqual(len(blocks), 2)
        self.assertEqual(blocks[0]["type"], "text")
        text_doc = json.loads(blocks[0]["text"])
        self.assertNotIn("data_base64", text_doc["keyframes"][0])
        self.assertEqual(Path(text_doc["keyframes"][0]["path"]).resolve(), kf_path.resolve())
        self.assertEqual(blocks[1]["type"], "image")
        self.assertEqual(blocks[1]["mimeType"], "image/jpeg")
        self.assertEqual(blocks[1]["data"], expected_b64)

        read_spec = [s for s in MOMO_MCP_TOOL_SPECS if s["name"] == "momo_read_stream_event"]
        with EphemeralMcpHttpServer(
            tool_specs=read_spec,
            call_tool=lambda name, a: read_stream_event(self.data, **a),
            server_name="momo-screen-test-mcp",
            max_result_chars=12_000,
        ) as srv:
            req = urllib.request.Request(
                srv.url,
                data=json.dumps({
                    "jsonrpc": "2.0",
                    "id": 7,
                    "method": "tools/call",
                    "params": {"name": "momo_read_stream_event", "arguments": {"id": event_id, "include_keyframes": True}},
                }).encode(),
                headers={"Content-Type": "application/json", "X-MoMo-Bridge": srv.token},
                method="POST",
            )
            with urllib.request.urlopen(req, timeout=5) as resp:
                http_reply = json.loads(resp.read().decode())
        http_blocks = http_reply["result"]["content"]
        self.assertFalse(http_reply["result"]["isError"])
        self.assertEqual(len(http_blocks), 2)
        self.assertNotIn("data_base64", json.loads(http_blocks[0]["text"])["keyframes"][0])
        self.assertEqual(http_blocks[1]["type"], "image")
        self.assertEqual(http_blocks[1]["data"], expected_b64)

        # 3. Stdio context_mcp: both MCPServer.call_tool and real stdio JSON-RPC pipe emit [TextContent, ImageContent].
        import context_mcp
        prev_ctx_env = os.environ.get("MOMO_CONTEXT_DIRECTORY")
        os.environ["MOMO_CONTEXT_DIRECTORY"] = str(self.ctx_dir)
        try:
            call_res = asyncio.run(
                context_mcp.server.call_tool("read_stream_event", {"id": event_id, "include_keyframes": True})
            )
        finally:
            if prev_ctx_env is None:
                os.environ.pop("MOMO_CONTEXT_DIRECTORY", None)
            else:
                os.environ["MOMO_CONTEXT_DIRECTORY"] = prev_ctx_env
        self.assertFalse(call_res.is_error)
        self.assertEqual(len(call_res.content), 2)
        self.assertEqual(call_res.content[0].type, "text")
        mcp_doc = json.loads(call_res.content[0].text)
        self.assertNotIn("data_base64", mcp_doc["keyframes"][0])
        self.assertEqual(Path(mcp_doc["keyframes"][0]["path"]).resolve(), kf_path.resolve())
        self.assertEqual(call_res.content[1].type, "image")
        self.assertEqual(call_res.content[1].mime_type, "image/jpeg")
        self.assertEqual(call_res.content[1].data, expected_b64)

        stdio_proc = subprocess.Popen(
            [sys.executable, "-B", str(ROOT / "Apps/MacApp/Context/context_mcp.py")],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env={**os.environ, "MOMO_CONTEXT_DIRECTORY": str(self.ctx_dir), "PYTHONDONTWRITEBYTECODE": "1"},
        )
        try:
            assert stdio_proc.stdin is not None and stdio_proc.stdout is not None
            stdio_proc.stdin.write(json.dumps({
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "test", "version": "1.0"}},
            }) + "\n")
            stdio_proc.stdin.flush()
            init_reply = json.loads(stdio_proc.stdout.readline())
            self.assertEqual(init_reply["id"], 1)
            self.assertNotIn("error", init_reply)
            stdio_proc.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
            stdio_proc.stdin.write(json.dumps({
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": {"name": "read_stream_event", "arguments": {"id": event_id, "include_keyframes": True}},
            }) + "\n")
            stdio_proc.stdin.flush()
            tool_reply = json.loads(stdio_proc.stdout.readline())
            stdio_proc.stdin.close()
            stdio_proc.wait(timeout=10)
        finally:
            if stdio_proc.poll() is None:
                stdio_proc.kill()
                stdio_proc.wait(timeout=5)
            if stdio_proc.stdout is not None:
                stdio_proc.stdout.close()
            if stdio_proc.stderr is not None:
                stdio_proc.stderr.close()
        self.assertEqual(tool_reply["id"], 2)
        stdio_blocks = tool_reply["result"]["content"]
        self.assertFalse(tool_reply["result"].get("isError", False))
        self.assertEqual(len(stdio_blocks), 2)
        self.assertNotIn("data_base64", json.loads(stdio_blocks[0]["text"])["keyframes"][0])
        self.assertEqual(stdio_blocks[1]["type"], "image")
        self.assertEqual(stdio_blocks[1]["mimeType"], "image/jpeg")
        self.assertEqual(stdio_blocks[1]["data"], expected_b64)

        # 4. CLI strips data_base64 and preserves path.
        cli = subprocess.run(
            [sys.executable, str(ROOT / "Apps/MacApp/Runtime/momo_cli.py"),
             "--data-dir", str(self.data), "streams", "read", event_id, "--include-keyframes"],
            text=True, capture_output=True, check=True,
            env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"},
        )
        cli_doc = json.loads(cli.stdout)
        self.assertEqual(len(cli_doc["keyframes"]), 1)
        self.assertNotIn("data_base64", cli_doc["keyframes"][0])
        self.assertEqual(Path(cli_doc["keyframes"][0]["path"]).resolve(), kf_path.resolve())

        # 5. DSH /momo/internal/superagent/pim JSON bridge strips data_base64 and preserves path.
        gateway = SuperAgentGateway.__new__(SuperAgentGateway)
        gateway.data, gateway.dsh_ready, gateway.bridge_secret = self.data, False, "test-secret"

        class _Req:
            headers = {"X-MoMo-Bridge": "test-secret"}
            async def read(self_inner):
                return json.dumps({
                    "op": "read_stream_event",
                    "args": {"id": event_id, "include_keyframes": True},
                }).encode()

        pim_resp = asyncio.run(gateway.handle_internal_pim(_Req()))
        self.assertEqual(pim_resp.status, 200)
        pim_doc = json.loads(pim_resp.text)
        self.assertEqual(len(pim_doc["keyframes"]), 1)
        self.assertNotIn("data_base64", pim_doc["keyframes"][0])
        self.assertEqual(Path(pim_doc["keyframes"][0]["path"]).resolve(), kf_path.resolve())

        # 6. Codex CodexIllustrationGenerator text tool runner strips data_base64, keeps path, and blocks egress override.
        illus_gen = CodexIllustrationGenerator.__new__(CodexIllustrationGenerator)
        illus_gen.data = self.data
        _, run_illus_tool = illus_gen._memory_tool_specs_and_runner()
        illus_doc = json.loads(run_illus_tool("read_stream_event", json.dumps({"id": event_id, "include_keyframes": True})))
        self.assertEqual(len(illus_doc["keyframes"]), 1)
        self.assertNotIn("data_base64", illus_doc["keyframes"][0])
        self.assertEqual(Path(illus_doc["keyframes"][0]["path"]).resolve(), kf_path.resolve())
        injected_err = json.loads(run_illus_tool("read_stream_event", json.dumps({
            "id": wechat_event_id,
            "egress_allowed": ["local_only", "redacted_cloud_ok", "cloud_ok"],
        })))
        self.assertIn("error", injected_err)


if __name__ == "__main__":
    unittest.main()

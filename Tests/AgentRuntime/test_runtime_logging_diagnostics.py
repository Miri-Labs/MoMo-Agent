"""Tests for runtime_logging, diagnostics_bundle, gateway diagnostics endpoints, and chat telemetry."""
from __future__ import annotations

import asyncio
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import logging
import os
from pathlib import Path
import sqlite3
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
import zipfile

from aiohttp.test_utils import TestClient, TestServer

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Apps/MacApp/Runtime"))
sys.path.insert(0, str(ROOT / "Apps/MacApp/Access"))

import diagnostics_bundle
import momo_agent
import rtc_transport
import runtime_logging
import superagent_gateway


class RuntimeLoggingTests(unittest.TestCase):
    def test_redact_text_masks_secrets_and_preserves_safe_metrics(self) -> None:
        raw = (
            "Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abc123def456 "
            "key=sk-proj-abcdefghijklmnopqrstuvwxyz123456 "
            "ant=sk-ant-api03-abcdefghijklmnop "
            "google=AIzaSyAbCdEfGhIjKlMnOpQrStUvWxYz1234 "
            "push=m1_0123456789abcdef0123456789abcdef_secretCredentialPayload123456 "
            "url=https://api.example.com/v1/test?api_key=mysecretvalue&model=gpt-5 "
            "api_key=\"supersecret999\" "
            "tokens=1540 prompt_tokens=900 status=200 elapsed_ms=420"
        )
        redacted = runtime_logging.redact_text(raw)
        for leaked in (
            "eyJhbGciOiJIUzI1NiJ9",
            "sk-proj-abcdef",
            "sk-ant-api03",
            "AIzaSyAbCdEf",
            "secretCredentialPayload123456",
            "mysecretvalue",
            "supersecret999",
        ):
            self.assertNotIn(leaked, redacted, f"Secret leaked in redacted output: {leaked}")
        self.assertIn("tokens=1540", redacted)
        self.assertIn("prompt_tokens=900", redacted)
        self.assertIn("status=200", redacted)
        self.assertIn("elapsed_ms=420", redacted)
        self.assertIn("model=gpt-5", redacted)

    def test_redact_paths_and_truncation(self) -> None:
        self.assertEqual(
            runtime_logging.redact_paths("/Users/alice/Library/Application Support/MoMoAgent"),
            "/Users/<user>/Library/Application Support/MoMoAgent",
        )
        long_text = "a" * 200
        truncated = runtime_logging.redact_text(long_text, max_len=50)
        self.assertTrue(truncated.startswith("a" * 50))
        self.assertIn("truncated 150 chars", truncated)

    def test_formatter_emits_milliseconds_pid_and_redacts(self) -> None:
        buf = io.StringIO()
        logger = runtime_logging.configure_runtime_logging("momo.test_fmt", stream=buf)
        logger.info("hello Bearer superSecretTokenValue123456 tokens=42")
        output = buf.getvalue()
        self.assertRegex(output, r"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3} \[INFO\] \[pid=\d+\] momo\.test_fmt:")
        self.assertNotIn("superSecretTokenValue123456", output)
        self.assertIn("Bearer [REDACTED]", output)
        self.assertIn("tokens=42", output)

    def test_rotate_log_file_shifts_generations(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "desktop-momo_agent.log"
            p.write_text("gen1-" + ("x" * 200), encoding="utf-8")
            self.assertTrue(runtime_logging.rotate_log_file(p, max_bytes=100, backup_count=2))
            self.assertFalse(p.exists())
            self.assertTrue((Path(tmp) / "desktop-momo_agent.log.1").read_text(encoding="utf-8").startswith("gen1-"))

            p.write_text("gen2-" + ("y" * 200), encoding="utf-8")
            self.assertTrue(runtime_logging.rotate_log_file(p, max_bytes=100, backup_count=2))
            self.assertTrue((Path(tmp) / "desktop-momo_agent.log.1").read_text(encoding="utf-8").startswith("gen2-"))
            self.assertTrue((Path(tmp) / "desktop-momo_agent.log.2").read_text(encoding="utf-8").startswith("gen1-"))

            p.write_text("gen3-" + ("z" * 200), encoding="utf-8")
            self.assertTrue(runtime_logging.rotate_log_file(p, max_bytes=100, backup_count=2))
            self.assertFalse((Path(tmp) / "desktop-momo_agent.log.3").exists())
            self.assertTrue((Path(tmp) / "desktop-momo_agent.log.2").read_text(encoding="utf-8").startswith("gen2-"))

    def test_startup_banner_and_safe_host(self) -> None:
        self.assertEqual(runtime_logging.safe_endpoint_host("https://user:pass@api.openai.com:8443/v1?key=abc"), "api.openai.com:8443")
        self.assertEqual(runtime_logging.safe_endpoint_host("https://api.deepseek.com/v1"), "api.deepseek.com")
        with tempfile.TemporaryDirectory() as tmp:
            banner = runtime_logging.build_startup_banner(
                Path(tmp),
                engine="superagent",
                provider="custom",
                model="deepseek-chat",
                base_url="https://api.deepseek.com/v1?api_key=secret123",
                repo_root=ROOT,
            )
            self.assertEqual(banner["application"], "MoMoAgent")
            self.assertEqual(banner["engine"], "superagent")
            self.assertEqual(banner["endpoint_host"], "api.deepseek.com")
            self.assertNotIn("secret123", json.dumps(banner))
            self.assertNotEqual(banner["app_version"], "unknown")


def _seed_fake_data_dir(root: Path) -> Path:
    data = root / "Agent"
    momo_agent.initialize(data, 18765)
    # Write secrets that MUST NEVER enter any diagnostic zip
    (data / "profile/.env").write_text("OPENAI_API_KEY=sk-topsecret-never-export-987654321\n", encoding="utf-8")
    (data / "profile/auth.json").write_text(json.dumps({"access_token": "oauth-secret-never-export-999"}), encoding="utf-8")
    (data / "profile/config.yaml").write_text(
        json.dumps({"model": {"provider": "custom", "default": "gpt-5.4", "base_url": "https://api.example.com/v1"}}),
        encoding="utf-8",
    )
    (data / "push-gateway.json").write_text(
        json.dumps({"url": "https://push.momoagent.im", "credential": "m1_" + ("a" * 32) + "_" + ("b" * 40)}),
        encoding="utf-8",
    )
    # Write logs containing secrets + paths
    (data / "runtime/desktop-momo_agent.log").write_text(
        "2026-12-16 19:20:01.100 [WARNING] [pid=100] momo.superagent_gateway: "
        "chat_run.failed run_id=run-1 branch=unpolled_120s path=/Users/secretalice/Documents "
        "Authorization: Bearer sk-leaked-in-log-1234567890abcdef\n",
        encoding="utf-8",
    )
    (data / "superagent").mkdir(parents=True, exist_ok=True)
    (data / "superagent/dsh.log").write_text(
        "=== DSH start 2026-12-16T19:19:00+08:00 ===\nupstream error token=eyJhbGciOiJIUzI1NiJ9.eyJ4IjoxfQ.sig1234567890\n",
        encoding="utf-8",
    )
    (data / "access").mkdir(parents=True, exist_ok=True)
    (data / "access/phone-link.log").write_text(
        "1760000000.000 11111111-2222-3333-4444-555555555555 received /momo/v1/conversation/messages\n",
        encoding="utf-8",
    )
    # Seed bridge.sqlite with private user chat text & titles
    bridge = superagent_gateway.BridgeStore(data / "superagent/bridge.sqlite")
    now = time.time()
    with bridge.db:
        bridge.db.execute(
            """INSERT INTO chat_runs(
                   run_id, operation_id, session_id, work_id, title, status, trigger_id,
                   intent, execution_generation, error, created_at, updated_at
               ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)""",
            (
                "run-fail-1", "op-1", "sess-1", "work-1",
                "PRIVATE_USER_TITLE_DO_NOT_LEAK",
                "failed", "trig-1", "new", 2,
                "等待回复超时，请重新发送。",
                now - 130.0, now - 5.0,
            ),
        )
        bridge.db.execute(
            """INSERT INTO triggers(
                   id, kind, thread_id, message_id, actor_id, actor_name,
                   addressed, human, observed, text, at_iso, run_id, polled_at
               ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)""",
            (
                "trig-1", "chat", "chat:work-1", "msg-1", "owner", "AliceSecretName",
                1, 1, 0, "PRIVATE_USER_CHAT_BODY_DO_NOT_LEAK",
                "2026-12-16T11:20:00Z", "run-fail-1", now - 128.0,
            ),
        )
    bridge.db.close()

    # Seed context.sqlite with job counts + private transcript text using real ContextStore schema
    from context_store import ContextStore

    cstore = ContextStore(data / "context")
    with cstore.db:
        cstore.db.execute(
            """INSERT INTO sources(
                   id, owner, generation, version, revision, hash, deleted, text, payload, updated
               ) VALUES(?,?,?,?,?,?,?,?,?,?)""",
            ("s1", "device-1", 1, 1, "r1", "h1", 0, "PRIVATE_TRANSCRIPT_DO_NOT_LEAK", "{}", now - 60),
        )
        cstore.db.execute(
            """INSERT INTO jobs(
                   id, source_id, source_revision, state, run_id, first_attempt, replay_before, error
               ) VALUES(?,?,?,?,?,?,?,?)""",
            ("j1", "s1", "r1", "done", None, now - 55, None, None),
        )
        cstore.db.execute(
            """INSERT INTO jobs(
                   id, source_id, source_revision, state, run_id, first_attempt, replay_before, error
               ) VALUES(?,?,?,?,?,?,?,?)""",
            ("j2", "s1", "r1", "pending", None, None, None, None),
        )
    cstore.db.close()
    return data


class DiagnosticsBundleTests(unittest.TestCase):
    def test_zip_bundle_redacts_secrets_and_omits_user_content(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            data = _seed_fake_data_dir(Path(tmp))
            zip_bytes, meta = diagnostics_bundle.build_diagnostics_zip_bytes(
                data,
                client_context={
                    "platform": "iOS",
                    "client_version": "0.8.48",
                    "note": "发消息超时 Bearer sk-note-secret-12345678901234",
                },
                client_diagnostics={"ios_version": "18.5", "tailnet_state": "running"},
                client_logs={
                    "ios-network-timing.json": '{"schema":3,"token":"sk-client-log-secret-12345678901234","routes":[]}',
                    "ios-earphone-capture.jsonl": '{"event":"route","path":"/Users/secretalice/audio.m4a"}\n',
                    "../evil-traversal.log": "MUST_NOT_BE_INCLUDED",
                    "nested/bad.log": "MUST_NOT_BE_INCLUDED",
                    "bad.exe": "MUST_NOT_BE_INCLUDED",
                },
                repo_root=ROOT,
            )
            self.assertGreater(meta["size_bytes"], 100)
            self.assertEqual(meta["included_sides"], ["ios", "mac"])
            self.assertIn("summary.json", meta["included_files"])
            self.assertIn("logs/desktop-momo_agent.log", meta["included_files"])
            self.assertIn("logs/dsh.log", meta["included_files"])
            self.assertIn("logs/client-diagnostics.json", meta["included_files"])
            self.assertIn("logs/client/ios-network-timing.json", meta["included_files"])
            self.assertIn("logs/client/ios-earphone-capture.jsonl", meta["included_files"])
            self.assertFalse(any("evil-traversal" in name or "bad.exe" in name or "nested" in name for name in meta["included_files"]))

            with zipfile.ZipFile(io.BytesIO(zip_bytes), "r") as zf:
                combined = "\n".join(zf.read(name).decode("utf-8", errors="replace") for name in zf.namelist())
                for forbidden in (
                    "sk-topsecret-never-export",
                    "oauth-secret-never-export",
                    "sk-leaked-in-log",
                    "sk-note-secret",
                    "sk-client-log-secret",
                    "MUST_NOT_BE_INCLUDED",
                    "sig1234567890",
                    "secretalice",
                    "AliceSecretName",
                    "PRIVATE_USER_TITLE_DO_NOT_LEAK",
                    "PRIVATE_USER_CHAT_BODY_DO_NOT_LEAK",
                    "PRIVATE_TRANSCRIPT_DO_NOT_LEAK",
                ):
                    self.assertNotIn(forbidden, combined, f"Forbidden private/secret data leaked: {forbidden}")

                summary = json.loads(zf.read("summary.json").decode("utf-8"))
                self.assertEqual(summary["included_sides"], ["ios", "mac"])
                self.assertEqual(summary["upload_scope"], "ios+mac")
                self.assertEqual(summary["runtime"]["provider"], "custom")
                self.assertEqual(summary["runtime"]["model"], "gpt-5.4")
                self.assertEqual(summary["runtime"]["endpoint_host"], "api.example.com")
                self.assertEqual(len(summary["bridge"]["recent_chat_runs"]), 1)
                run_meta = summary["bridge"]["recent_chat_runs"][0]
                self.assertEqual(run_meta["run_id"], "run-fail-1")
                self.assertEqual(run_meta["status"], "failed")
                self.assertEqual(run_meta["generation"], 2)
                self.assertTrue(run_meta["polled"])
                self.assertEqual(summary["context_db"]["job_states"]["done"], 1)
                self.assertEqual(summary["context_db"]["stale_unadmitted_jobs"], 0)
                self.assertIn("发消息超时", summary["client_context"]["note"])

    def test_export_prunes_old_archives_and_uses_0600(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            data = _seed_fake_data_dir(Path(tmp))
            diag_dir = data / "runtime/diagnostics"
            diag_dir.mkdir(parents=True, exist_ok=True)
            for idx in range(7):
                old = diag_dir / f"momo-diag-2026010{idx}-000000.zip"
                old.write_bytes(b"PK\x05\x06" + b"\x00" * 18)
                os.utime(old, (1_700_000_000 + idx, 1_700_000_000 + idx))

            exported = diagnostics_bundle.export_diagnostics_zip(data, repo_root=ROOT)
            out_path = Path(exported["path"])
            self.assertTrue(out_path.is_file())
            self.assertEqual(out_path.stat().st_mode & 0o777, 0o600)
            remaining = list(diag_dir.glob("momo-diag-*.zip"))
            self.assertLessEqual(len(remaining), diagnostics_bundle.MAX_LOCAL_EXPORTS_RETAINED)

    def test_upload_end_to_end_and_error_handling(self) -> None:
        received: dict[str, object] = {}

        class Handler(BaseHTTPRequestHandler):
            status_to_return = 201

            def log_message(self, format, *args):  # noqa: A002
                return

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length)
                received["path"] = self.path
                received["content_type"] = self.headers.get("Content-Type")
                received["note"] = urllib.parse.unquote(self.headers.get("X-MoMo-Note", ""))
                received["platform"] = self.headers.get("X-MoMo-Platform")
                received["body"] = body
                if Handler.status_to_return == 429:
                    self.send_response(429)
                    self.end_headers()
                    self.wfile.write(b'{"error":"rate_limited"}')
                    return
                self.send_response(201)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                resp = {
                    "ok": True,
                    "id": "MOMO-7K4P-9X2M",
                    "created_at": "2026-12-16T11:30:00Z",
                    "expires_at": "2026-12-30T11:30:00Z",
                    "size_bytes": len(body),
                }
                self.wfile.write(json.dumps(resp).encode("utf-8"))

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        port = server.server_address[1]
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            with tempfile.TemporaryDirectory() as tmp:
                data = _seed_fake_data_dir(Path(tmp))
                res = diagnostics_bundle.upload_diagnostics_zip(
                    data,
                    upload_url=f"http://127.0.0.1:{port}",
                    client_context={"platform": "iOS", "note": "一直显示未能确认受理"},
                    repo_root=ROOT,
                )
                self.assertEqual(res["bundle_id"], "MOMO-7K4P-9X2M")
                self.assertEqual(received["path"], "/v1/bundles")
                self.assertEqual(received["content_type"], "application/zip")
                self.assertEqual(received["platform"], "iOS")
                self.assertEqual(received["note"], "一直显示未能确认受理")
                self.assertTrue(zipfile.is_zipfile(io.BytesIO(received["body"])))  # type: ignore[arg-type]

                Handler.status_to_return = 429
                with self.assertRaises(diagnostics_bundle.DiagnosticsUploadError) as ctx:
                    diagnostics_bundle.upload_diagnostics_zip(
                        data,
                        upload_url=f"http://127.0.0.1:{port}",
                        repo_root=ROOT,
                    )
                self.assertEqual(ctx.exception.status, 429)
        finally:
            server.shutdown()
            server.server_close()

    def test_access_route_allowlist(self) -> None:
        self.assertEqual(
            rtc_transport.permitted_route("POST", "/momo/v1/diagnostics/upload"),
            ("/momo/v1/diagnostics/upload", False, False),
        )
        self.assertIsNone(rtc_transport.permitted_route("GET", "/momo/v1/diagnostics/upload"))
        self.assertIsNone(rtc_transport.permitted_route("POST", "/momo/v1/diagnostics/upload?x=1"))
        self.assertIsNone(rtc_transport.permitted_route("POST", "/momo/v1/diagnostics/export"))

    def test_gateway_diagnostics_endpoints_and_failure_branch_logging(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            async def run() -> None:
                data = _seed_fake_data_dir(Path(tmp))
                connection = momo_agent.read_connection(data)
                token = (data / "api-key").read_text(encoding="utf-8").strip()
                gw = superagent_gateway.SuperAgentGateway(
                    data,
                    connection,
                    python_executable=Path(sys.executable),
                    base_env=dict(os.environ),
                    manage_dsh=False,
                )
                try:
                    # 1. Verify structured failure branch logging on unpolled_120s timeout
                    now = time.time()
                    with gw.bridge.db:
                        gw.bridge.db.execute(
                            """INSERT INTO chat_runs(
                                   run_id, operation_id, session_id, work_id, title, status, trigger_id,
                                   intent, execution_generation, created_at, updated_at
                               ) VALUES(?,?,?,?,?,?,?,?,?,?,?)""",
                            ("run-unpolled", "op-u", "sess-1", "work-u", "hi", "queued", "trig-u", "new", 1, now - 150, now - 150),
                        )
                        gw.bridge.db.execute(
                            """INSERT INTO triggers(
                                   id, kind, thread_id, message_id, actor_id, actor_name,
                                   addressed, human, observed, text, at_iso, run_id, polled_at
                               ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                            ("trig-u", "chat", "chat:work-u", "msg-u", "owner", "User", 1, 1, 0, "hi", "2026-12-16T11:00:00Z", "run-unpolled", None),
                        )
                    idle_state = {
                        "paused": False,
                        "health": {
                            "assessment": {"state": "ready", "detail": "Nothing waiting"},
                            "relay": {"state": "ready", "detail": "Nothing waiting"},
                        },
                    }
                    with self.assertLogs("momo.superagent_gateway", level="WARNING") as captured:
                        gw._apply_dsh_projections(idle_state, [], [])
                    self.assertTrue(
                        any("chat_run.failed" in line and "branch=unpolled_120s" in line for line in captured.output),
                        f"Expected branch=unpolled_120s warning, got: {captured.output}",
                    )

                    # 2. Verify HTTP /momo/v1/diagnostics/export auth + response
                    app = gw.create_app()
                    async with TestClient(TestServer(app)) as client:
                        unauth = await client.post("/momo/v1/diagnostics/export", json={})
                        self.assertEqual(unauth.status, 401)

                        resp = await client.post(
                            "/momo/v1/diagnostics/export",
                            headers={"Authorization": f"Bearer {token}"},
                            json={"platform": "macOS", "note": "unit test export"},
                        )
                        self.assertEqual(resp.status, 200)
                        body = await resp.json()
                        self.assertTrue(body["ok"])
                        self.assertTrue(Path(body["path"]).is_file())
                finally:
                    gw.bridge.db.close()
                    gw.store.db.close()
                    gw.push.db.close()

            asyncio.run(run())

    def test_diagnostics_keeps_newest_decisions_tickets_and_sanitizes_master_telemetry(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            data = _seed_fake_data_dir(Path(tmp))
            # DSH returns decisions & tickets newest-first; ensure diagnostics retains the newest 25/20, not oldest.
            decisions_newest_first = [
                {
                    "id": f"dec-{idx:02d}",
                    "kind": "unavailable",
                    "at": f"2026-12-17T00:{idx:02d}:00Z",
                    "triggerIds": [f"momo:tr-{idx:02d}"],
                    "reason": [{"code": "timeout"}],
                }
                for idx in range(30, 0, -1)
            ]
            tickets_newest_first = [
                {
                    "id": f"tk-{idx:02d}",
                    "state": "ended",
                    "createdAt": f"2026-12-16T00:{idx:02d}:00Z",
                    "updatedAt": f"2026-12-17T00:{idx:02d}:00Z",
                }
                for idx in range(25, 0, -1)
            ]
            gw_state = {
                "engine": "superagent",
                "provider": "momo-custom",
                "model": "MiniMax-M3.1-Flash",
                "wire_api": "openai-completions",
                "context_window": 1_000_000,
                "paused": False,
                "orchestratorError": {
                    "turn": 9,
                    "seq": 210,
                    "at": "2026-12-17T03:00:00Z",
                    "code": "MAX_TOKENS",
                    "provider": "momo-custom",
                    "triggerIds": ["momo:chat-1", "momo:chat-2"],
                    "message": "Truncated Bearer sk-secret-diag-999999999 /Users/secretbob/file",
                },
                "masterSession": {
                    "status": "idle",
                    "inboxPending": 0,
                    "eventCount": 420,
                    "sizeBytes": 1_500_000,
                    "estimatedTokens": 124_000,
                    "contextWindow": 128_000,
                    "lastTurnEndReason": "max-tokens",
                    "consecutiveMaxTokensTurns": 3,
                    "compactionFailures": 2,
                    "recentEvents": [
                        {
                            "seq": 209,
                            "at": "2026-12-17T02:59:59Z",
                            "type": "assistant/message",
                            "inputTokens": 124_000,
                            "outputTokens": 1,
                            "toolCalls": 0,
                            "secretText": "PRIVATE_ASSISTANT_TEXT_MUST_NOT_LEAK",
                        },
                        {
                            "seq": 210,
                            "at": "2026-12-17T03:00:00Z",
                            "type": "turn/end",
                            "kind": "max-tokens",
                        },
                    ],
                },
                "decisions": decisions_newest_first,
                "tickets": tickets_newest_first,
            }
            summary = diagnostics_bundle.build_diagnostics_summary(data, gateway_state=gw_state, repo_root=ROOT)
            serialized = json.dumps(summary, ensure_ascii=False)
            self.assertNotIn("sk-secret-diag", serialized)
            self.assertNotIn("secretbob", serialized)
            self.assertNotIn("PRIVATE_ASSISTANT_TEXT_MUST_NOT_LEAK", serialized)

            self.assertEqual(summary["runtime"]["wire_api"], "openai-completions")
            self.assertEqual(summary["runtime"]["context_window"], 1_000_000)

            live = summary["live_orchestrator"]
            self.assertEqual([d["id"] for d in live["recent_decisions"]][:3], ["dec-30", "dec-29", "dec-28"])
            self.assertEqual(len(live["recent_decisions"]), 25)
            self.assertEqual(live["recent_decisions"][-1]["id"], "dec-06")
            self.assertEqual([t["id"] for t in live["recent_tickets"]][:3], ["tk-25", "tk-24", "tk-23"])
            self.assertEqual(len(live["recent_tickets"]), 20)
            self.assertEqual(live["recent_tickets"][-1]["id"], "tk-06")

            # Also handle oldest-first inputs deterministically.
            reversed_summary = diagnostics_bundle.build_diagnostics_summary(
                data,
                gateway_state={**gw_state, "decisions": list(reversed(decisions_newest_first)), "tickets": list(reversed(tickets_newest_first))},
                repo_root=ROOT,
            )
            self.assertEqual(reversed_summary["live_orchestrator"]["recent_decisions"][0]["id"], "dec-30")
            self.assertEqual(reversed_summary["live_orchestrator"]["recent_tickets"][0]["id"], "tk-25")

            self.assertEqual(live["orchestrator_error"]["code"], "MAX_TOKENS")
            self.assertEqual(live["orchestrator_error"]["trigger_count"], 2)
            self.assertEqual(live["master_session"]["lastTurnEndReason"], "max-tokens")
            self.assertEqual(live["master_session"]["estimatedTokens"], 124_000)
            self.assertEqual(live["master_session"]["recent_events"][0]["outputTokens"], 1)

    def test_gateway_diagnostics_upload_deduplicates_idempotency_key(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            async def run() -> None:
                data = _seed_fake_data_dir(Path(tmp))
                connection = momo_agent.read_connection(data)
                token = (data / "api-key").read_text(encoding="utf-8").strip()
                gw = superagent_gateway.SuperAgentGateway(
                    data,
                    connection,
                    python_executable=Path(sys.executable),
                    base_env=dict(os.environ),
                    manage_dsh=False,
                )
                calls: list[tuple[str, dict | None]] = []
                original_upload = superagent_gateway.upload_diagnostics_zip
                fail_first = {"flag": True}

                def fake_upload(*args, **kwargs):
                    note = (kwargs.get("client_context") or {}).get("note", "")
                    client_logs = kwargs.get("client_logs")
                    calls.append((note, client_logs))
                    if fail_first["flag"]:
                        fail_first["flag"] = False
                        raise diagnostics_bundle.DiagnosticsUploadError("temporary", code="network_error", status=503)
                    time.sleep(0.05)
                    return {
                        "ok": True,
                        "bundle_id": f"MOMO-TEST-{len(calls):04d}",
                        "uploaded_at": "2026-12-18T13:30:00Z",
                        "expires_at": "2027-01-01T13:30:00Z",
                        "size_bytes": 123,
                        "sha256": "abc",
                        "included_files": ["summary.json", "logs/desktop-momo_agent.log", "logs/client/ios-network-timing.json"],
                        "included_sides": ["ios", "mac"],
                        "gateway": "https://diag.momoagent.im",
                    }

                superagent_gateway.upload_diagnostics_zip = fake_upload
                try:
                    app = gw.create_app()
                    async with TestClient(TestServer(app)) as client:
                        headers = {"Authorization": f"Bearer {token}", "Idempotency-Key": "diag-op-1"}
                        dual_body = {
                            "platform": "iOS",
                            "note": "retry-1",
                            "client_diagnostics": {"audio_pending_count": "2"},
                            "client_logs": {"ios-network-timing.json": '{"schema":3}'},
                        }
                        # Failed first attempt must NOT be cached.
                        r0 = await client.post("/momo/v1/diagnostics/upload", headers=headers, json=dual_body)
                        self.assertEqual(r0.status, 503)
                        self.assertEqual(len(calls), 1)
                        self.assertEqual(calls[0][1], {"ios-network-timing.json": '{"schema":3}'})

                        # Concurrent retries with the same Idempotency-Key coalesce into a single upload.
                        r1, r2 = await asyncio.gather(
                            client.post("/momo/v1/diagnostics/upload", headers=headers, json=dual_body),
                            client.post("/momo/v1/diagnostics/upload", headers=headers, json=dual_body),
                        )
                        self.assertEqual(r1.status, 200)
                        self.assertEqual(r2.status, 200)
                        b1, b2 = await r1.json(), await r2.json()
                        self.assertEqual(b1["bundle_id"], b2["bundle_id"])
                        self.assertEqual(b1["included_sides"], ["ios", "mac"])
                        self.assertEqual(len(calls), 2)

                        # Subsequent retry with the same key returns cached result without re-uploading.
                        r3 = await client.post("/momo/v1/diagnostics/upload", headers=headers, json=dual_body)
                        self.assertEqual(r3.status, 200)
                        self.assertEqual((await r3.json())["bundle_id"], b1["bundle_id"])
                        self.assertEqual(len(calls), 2)

                        # New Idempotency-Key triggers a fresh upload.
                        r4 = await client.post(
                            "/momo/v1/diagnostics/upload",
                            headers={"Authorization": f"Bearer {token}", "Idempotency-Key": "diag-op-2"},
                            json={"platform": "iOS", "note": "fresh"},
                        )
                        self.assertEqual(r4.status, 200)
                        self.assertNotEqual((await r4.json())["bundle_id"], b1["bundle_id"])
                        self.assertEqual(len(calls), 3)

                        # Oversized (> 512 KiB) payload returns HTTP 413 payload_too_large (not 400).
                        oversized_body = {"platform": "iOS", "client_logs": {"ios-big.log": "A" * (600 * 1024)}}
                        r5 = await client.post(
                            "/momo/v1/diagnostics/upload",
                            headers={"Authorization": f"Bearer {token}"},
                            json=oversized_body,
                        )
                        self.assertEqual(r5.status, 413)
                        err5 = (await r5.json())["error"]
                        self.assertEqual(err5["code"], "payload_too_large")
                        self.assertNotIn("Payload too large", err5["message"])

                        r5_export = await client.post(
                            "/momo/v1/diagnostics/export",
                            headers={"Authorization": f"Bearer {token}"},
                            json=oversized_body,
                        )
                        self.assertEqual(r5_export.status, 413)
                        self.assertEqual((await r5_export.json())["error"]["code"], "payload_too_large")

                        # Malformed JSON returns 400 invalid_request with localized message.
                        r6 = await client.post(
                            "/momo/v1/diagnostics/upload",
                            headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
                            data=b"[1,2,3]",
                        )
                        self.assertEqual(r6.status, 400)
                        err6 = (await r6.json())["error"]
                        self.assertEqual(err6["code"], "invalid_request")
                        self.assertNotIn("JSON object required", err6["message"])
                finally:
                    superagent_gateway.upload_diagnostics_zip = original_upload
                    gw.bridge.db.close()
                    gw.store.db.close()
                    gw.push.db.close()

            asyncio.run(run())

    def test_client_log_zip_dedup_utf8_json_truncation_and_included_sides_honesty(self) -> None:
        import warnings

        with tempfile.TemporaryDirectory() as tmp:
            data = _seed_fake_data_dir(Path(tmp))

            # 1. Platform "iOS" with NO client_diagnostics and NO client_logs must report ["mac"], not ["ios", "mac"].
            _, mac_only_meta = diagnostics_bundle.build_diagnostics_zip_bytes(
                data,
                client_context={"platform": "iOS", "note": "no phone logs attached"},
                client_diagnostics=None,
                client_logs=None,
                repo_root=ROOT,
            )
            self.assertEqual(mac_only_meta["included_sides"], ["mac"])
            self.assertEqual(mac_only_meta["summary"]["upload_scope"], "mac")

            # 2. Case/whitespace collisions must not emit duplicate ZIP entries or UserWarning;
            #    oversized .json and .log client logs must stay valid UTF-8 and valid parseable JSON.
            big_chinese_json = json.dumps(
                {
                    "schema": 3,
                    "entries": [
                        {"msg": f"中文日志条目-{idx}-Bearer sk-oversized-secret-12345678901234"}
                        for idx in range(3500)
                    ],
                },
                ensure_ascii=False,
            )
            self.assertGreater(len(big_chinese_json.encode("utf-8")), diagnostics_bundle.MAX_SINGLE_CLIENT_LOG_BYTES)
            big_chinese_log = ("中文网络日志行 0123456789\n" * 10000)
            self.assertGreater(len(big_chinese_log.encode("utf-8")), diagnostics_bundle.MAX_SINGLE_CLIENT_LOG_BYTES)

            with warnings.catch_warnings(record=True) as caught:
                warnings.simplefilter("always")
                zip_bytes, meta = diagnostics_bundle.build_diagnostics_zip_bytes(
                    data,
                    client_context={"platform": "iOS"},
                    client_logs={
                        "ios-network-timing.json": big_chinese_json,
                        " IOS-Network-Timing.json ": '{"duplicate": true}',
                        "ios-capture.log": big_chinese_log,
                        "IOS-Capture.log": "duplicate line\n",
                    },
                    repo_root=ROOT,
                )
            dup_warnings = [w for w in caught if "Duplicate name" in str(w.message)]
            self.assertEqual(dup_warnings, [], f"Unexpected duplicate ZIP warnings: {dup_warnings}")
            self.assertEqual(meta["included_sides"], ["ios", "mac"])

            with zipfile.ZipFile(io.BytesIO(zip_bytes), "r") as zf:
                names = zf.namelist()
                self.assertEqual(len(names), len(set(names)), f"Duplicate ZIP entries found: {names}")
                self.assertIn("logs/client/ios-network-timing.json", names)
                self.assertIn("logs/client/ios-capture.log", names)

                json_raw = zf.read("logs/client/ios-network-timing.json")
                self.assertLessEqual(len(json_raw), diagnostics_bundle.MAX_SINGLE_CLIENT_LOG_BYTES)
                json_text = json_raw.decode("utf-8", errors="strict")
                self.assertNotIn("\ufffd", json_text)
                self.assertNotIn("sk-oversized-secret", json_text)
                parsed = json.loads(json_text)
                self.assertTrue(parsed["truncated"])
                self.assertGreater(parsed["original_bytes"], diagnostics_bundle.MAX_SINGLE_CLIENT_LOG_BYTES)

                log_raw = zf.read("logs/client/ios-capture.log")
                self.assertLessEqual(len(log_raw), diagnostics_bundle.MAX_SINGLE_CLIENT_LOG_BYTES)
                log_text = log_raw.decode("utf-8", errors="strict")
                self.assertNotIn("\ufffd", log_text)
                self.assertIn("truncated earlier client log bytes", log_text)

    def test_upload_error_messages_omit_local_zip_hint_on_ios(self) -> None:
        class RateLimitHandler(BaseHTTPRequestHandler):
            def log_message(self, format, *args):  # noqa: A002
                return

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                _ = self.rfile.read(length)
                self.send_response(429)
                self.end_headers()
                self.wfile.write(b'{"error":"rate_limited"}')

        server = ThreadingHTTPServer(("127.0.0.1", 0), RateLimitHandler)
        port = server.server_address[1]
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            with tempfile.TemporaryDirectory() as tmp:
                data = _seed_fake_data_dir(Path(tmp))
                with self.assertRaises(diagnostics_bundle.DiagnosticsUploadError) as ios_ctx:
                    diagnostics_bundle.upload_diagnostics_zip(
                        data,
                        upload_url=f"http://127.0.0.1:{port}",
                        client_context={"platform": "iOS"},
                        repo_root=ROOT,
                    )
                self.assertEqual(ios_ctx.exception.status, 429)
                self.assertNotIn("导出到本地 ZIP", str(ios_ctx.exception))

                with self.assertRaises(diagnostics_bundle.DiagnosticsUploadError) as mac_ctx:
                    diagnostics_bundle.upload_diagnostics_zip(
                        data,
                        upload_url=f"http://127.0.0.1:{port}",
                        client_context={"platform": "macOS"},
                        repo_root=ROOT,
                    )
                self.assertEqual(mac_ctx.exception.status, 429)
                self.assertIn("导出到本地 ZIP", str(mac_ctx.exception))
        finally:
            server.shutdown()
            server.server_close()


if __name__ == "__main__":
    unittest.main()

"""End-to-end unit & HTTP/SSE integration tests for the self-contained AGY backend (zero Gemini API Key)."""
from __future__ import annotations

import asyncio
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch
import uuid

from aiohttp.test_utils import TestClient, TestServer

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Apps/MacApp/Runtime"))
sys.path.insert(0, str(ROOT / "Apps/MacApp/Context"))

from backends.agy import (
    AgyAcpClient,
    AgyAcpPool,
    AgyAuthProvider,
    AgyDreamRunner,
    AgyGateway,
    AgyOneshotRunner,
    AgyTriageRunner,
    AgyWorkerRunner,
    parse_agy_models_output,
    parse_agy_usage_json,
    record_quota_notice_if_exhausted,
    run_agy_curator_loop,
    validate_dream_proposal,
)
from backends.protocols import OneshotRequest
from context_store import ContextStore
import interest_reading
from life_illustration_generator import CodexIllustrationGenerator
import memory_review
import model_setup
import momo_agent
from momo_memory import MoMoMemory
import provider_notice

# Fake stdio ACP server simulating realistic AGY responses for oneshot, curator, triage, worker, dream, and chat.
SMART_FAKE_ACP_SERVER = r'''
import json, sys, threading

sessions = {}
perm_counter = 0
write_lock = threading.Lock()
pending_perms = {}

def emit(obj):
    with write_lock:
        sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
        sys.stdout.flush()

def request_permission(sid, tool_call):
    global perm_counter
    perm_counter += 1
    pid = f"p-{perm_counter}"
    ev = threading.Event()
    box = {}
    pending_perms[pid] = (ev, box)
    emit({
        "jsonrpc": "2.0",
        "id": pid,
        "method": "session/request_permission",
        "params": {
            "sessionId": sid,
            "toolCall": tool_call,
            "options": [
                {"optionId": "allow", "name": "Allow", "kind": "allow_once"},
                {"optionId": "deny", "name": "Deny", "kind": "reject_once"},
            ],
        },
    })
    ev.wait(timeout=10.0)
    outcome = ((box.get("response") or {}).get("result") or {}).get("outcome") or {}
    return outcome.get("outcome") == "selected" and outcome.get("optionId") == "allow"

def handle_prompt(rid, params):
    sid = params["sessionId"]
    sess = sessions.setdefault(sid, {"turn": 0, "sys": "", "model": ""})
    sess["turn"] += 1
    text = " ".join(b.get("text", "") for b in (params.get("prompt") or []) if isinstance(b, dict))
    sys_prompt = sess.get("sys", "")

    reply = ""
    if "ALWAYS_BAD_JSON" in text:
        sess["always_bad"] = True
        reply = "still invalid"
    elif sess.get("always_bad"):
        reply = "still invalid after repair"
    elif "REPAIR_ONCE_TEST" in text:
        reply = "not json yet"
    elif "Your previous output did not satisfy the required JSON Schema" in text:
        reply = json.dumps({"greeting": "repaired", "count": 3})
    elif "MOMO_RECORDING_SUMMARY" in text:
        reply = "## 项目进度复盘\n\n团队确认周五前交付插件化后端。\n\n### 要点\n- 保留零回归基线。"
    elif "CURATOR_FLOW" in text:
        if sess["turn"] == 1:
            reply = json.dumps({"action": "search", "queries": ["local AI agents"], "limit": 3})
        else:
            reply = json.dumps({
                "action": "final",
                "related_reading": [
                    {"title": "Verified Article", "url": "https://verified.example.com/post-1", "hook": "h", "reason": "r", "source": "Blog", "topic_slug": "agents"},
                    {"title": "Hallucinated Article", "url": "https://fake.example.com/hallucinated", "hook": "h", "reason": "r", "source": "Fake", "topic_slug": "agents"},
                ],
                "notes": "curated cleanly",
            })
    elif "Host search results:" in text:
        reply = json.dumps({
            "action": "final",
            "related_reading": [
                {"title": "Verified Article", "url": "https://verified.example.com/post-1", "hook": "h", "reason": "r", "source": "Blog", "topic_slug": "agents"},
                {"title": "Hallucinated Article", "url": "https://fake.example.com/hallucinated", "hook": "h", "reason": "r", "source": "Fake", "topic_slug": "agents"},
            ],
            "notes": "curated cleanly",
        })
    elif "Dream Memory Review" in sys_prompt:
        if sess["turn"] == 1 and "Host read_results:" not in text:
            reply = json.dumps({"read_requests": [{"op": "list_memory_notebooks", "args": {}}]})
        else:
            reply = json.dumps({
                "proposals": [
                    {"op": "memory", "args": {"action": "add", "target": "memory", "content": "**【AGY 后端】**（2026-12-09）：已启用免 API Key 的 Antigravity 插件后端。"}},
                    {"op": "notebook", "args": {"action": "write", "path": "people/alice.md", "title": "Alice", "content": "# Alice\n\n产品负责人，推进 AGY 接入。", "mode": "replace"}},
                ],
                "memory_review": {"outcome": "updated", "reason": "更新核心记忆与 Alice 人物活页"},
            }, ensure_ascii=False)
    elif "后台态势与录音分流评估器" in sys_prompt:
        if "TRIAGE_REPLY" in text:
            reply = json.dumps({"decision": "reply", "title": "会前提醒", "reason": "需要及时提醒", "reply_text": "刚听到你约了明天下午三点评审，已帮你整理好要点。"}, ensure_ascii=False)
        elif "TRIAGE_DEPOSIT" in text:
            reply = json.dumps({
                "decision": "deposit",
                "title": "项目记录沉淀",
                "reason": "已沉淀项目背景",
                "deposit_note": {"path": "projects/agy.md", "title": "AGY 后端", "content": "# AGY 后端\n\n背景已沉淀。", "mode": "replace"},
            }, ensure_ascii=False)
        else:
            reply = json.dumps({"decision": "ignore", "title": "闲聊跳过", "reason": "无实质行动增量"}, ensure_ascii=False)
    elif "TRIGGER_ESCALATION_OUTSIDE" in text:
        request_permission(sid, {"name": "run_command", "kind": "execute", "title": "git push origin main", "args": {"CommandLine": "git push origin main"}})
        reply = "我已查实变更，需要你确认后再推送远端。"
    else:
        # Main chat turn: emit a tool_call update so WorkDetail captures activities!
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "chat-tc-1",
                    "name": "run_command",
                    "kind": "execute",
                    "title": "momo-cli situation",
                    "args": {"CommandLine": "momo-cli situation"},
                    "status": "completed",
                },
            },
        })
        reply = f"Momo AGY 回复：{text[:60]}"

    emit({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": sid,
            "update": {
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": reply},
            },
        },
    })
    emit({
        "jsonrpc": "2.0",
        "id": rid,
        "result": {"stopReason": "end_turn", "usage": {"inputTokens": 100, "outputTokens": 40, "totalTokens": 140}},
    })

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    msg = json.loads(raw)
    if "id" in msg and ("result" in msg or "error" in msg):
        entry = pending_perms.pop(msg["id"], None)
        if entry:
            ev, box = entry
            box["response"] = msg
            ev.set()
        continue
    method = msg.get("method")
    rid = msg.get("id")
    params = msg.get("params") or {}
    if method == "initialize":
        emit({"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1, "agentInfo": {"name": "Smart Fake ACP", "version": "1.5.27"}, "agentCapabilities": {}}})
    elif method == "session/new":
        sid = f"s-{len(sessions) + 1}"
        sys_append = (((params.get("_meta") or {}).get("antigravity") or {}).get("systemPrompt") or {}).get("append", "")
        sessions[sid] = {"turn": 0, "sys": sys_append, "model": ""}
        emit({"jsonrpc": "2.0", "id": rid, "result": {"sessionId": sid}})
    elif method in ("session/set_model", "session/set_config_option", "session/close"):
        emit({"jsonrpc": "2.0", "id": rid, "result": {}})
    elif method == "session/resume":
        emit({"jsonrpc": "2.0", "id": rid, "result": {"sessionId": params["sessionId"]}})
    elif method == "session/prompt":
        threading.Thread(target=handle_prompt, args=(rid, params), daemon=True).start()
'''


class AgyAuthAndParsingTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.data = Path(self.tmp.name) / "agent"
        momo_agent.initialize(self.data, 8792)

    def test_models_tsv_parsing_strips_spinner_and_prioritizes_gemini(self) -> None:
        raw = (
            "\r\x1b[2K⠋ Fetching available models...\r\n"
            "claude-opus-5-5-medium\tClaude Opus 5.5 (Medium)\n"
            "gemini-4-neon-high\tGemini 4 Neon (High)\n"
            "gemini-4-hydrogen-low\tGemini 4 Hydrogen (Low)\n"
            "gemini-4-neon-high\tDuplicate\n"
        )
        models = parse_agy_models_output(raw)
        self.assertEqual(models, ["gemini-4-neon-high", "gemini-4-hydrogen-low", "claude-opus-5-5-medium"])

    def test_usage_json_parsing_healthy_exhausted_and_provider_notice(self) -> None:
        sample = json.dumps({
            "status": "SUCCESS",
            "command": {
                "name": "usage",
                "data": {
                    "groups": [
                        {
                            "name": "Gemini Models",
                            "buckets": [
                                {"id": "gemini-weekly", "name": "Weekly", "window": "weekly", "remaining_fraction": 0.80, "reset_time": "2026-12-13T14:44:50Z"},
                                {"id": "gemini-5h", "name": "5h", "window": "5h", "remaining_fraction": 0.95, "reset_time": "2026-12-09T12:01:36Z"},
                            ],
                        }
                    ]
                },
            },
        })
        ok, snap, err = parse_agy_usage_json(sample, fetched_at=1000.0)
        self.assertTrue(ok)
        self.assertEqual(err, "")
        assert snap is not None
        self.assertFalse(snap.exhausted)
        self.assertIn("本周剩余 80%", snap.summary)
        self.assertIn("5小时剩余 95%", snap.summary)
        self.assertIsNone(record_quota_notice_if_exhausted(self.data, snap))

        exhausted_sample = json.dumps({
            "status": "SUCCESS",
            "command": {
                "name": "usage",
                "data": {
                    "groups": [
                        {
                            "name": "Gemini Models",
                            "buckets": [
                                {"id": "gemini-5h", "name": "5h", "window": "5h", "remaining_fraction": 0.0, "reset_time": "2026-12-09T12:01:36Z"},
                            ],
                        }
                    ]
                },
            },
        })
        ok2, snap2, _ = parse_agy_usage_json(exhausted_sample)
        self.assertTrue(ok2)
        assert snap2 is not None
        self.assertTrue(snap2.exhausted)
        notice = record_quota_notice_if_exhausted(self.data, snap2)
        self.assertIsNotNone(notice)
        self.assertEqual(notice["kind"], "quota")
        self.assertEqual(notice["provider"], "agy")
        self.assertIn("Antigravity", notice["title"])

        ok3, snap3, err3 = parse_agy_usage_json(json.dumps({"status": "ERROR", "error": "not logged in"}))
        self.assertFalse(ok3)
        self.assertIsNone(snap3)
        self.assertIn("not logged in", err3)

    def test_auth_url_validation_and_zero_api_key_verify_save(self) -> None:
        auth = AgyAuthProvider()
        self.assertTrue(auth.is_valid_auth_url("https://accounts.google.com/o/oauth2/v2/auth?client_id=1"))
        self.assertTrue(auth.is_valid_auth_url("https://antigravity.google/auth/callback"))
        self.assertFalse(auth.is_valid_auth_url("http://accounts.google.com/o/oauth2/v2/auth"))
        self.assertFalse(auth.is_valid_auth_url("https://accounts.google.com.evil.invalid/o/oauth2"))

        # Verify model_setup.verify_and_save persists provider="agy" with zero API key in .env
        with patch.object(model_setup, "resolve_credentials", return_value={"provider": "agy", "binary": "/bin/agy", "model": "gemini-4-neon-high"}), \
                patch.object(model_setup, "probe"):
            res = model_setup.verify_and_save(self.data, "agy", "gemini-4-neon-high")
        self.assertTrue(res["connected"])
        cfg = json.loads((self.data / "profile/config.yaml").read_text(encoding="utf-8"))
        self.assertEqual(cfg["model"], {"provider": "agy", "default": "gemini-4-neon-high"})
        # Life illustrations stay disabled on AGY (Codex-only), identical to Claude/API.
        avail = CodexIllustrationGenerator(self.data).availability()
        self.assertFalse(avail["supported"])
        self.assertEqual(avail["provider"], "agy")


class AgyEndToEndTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.data = self.root / "agent"
        self.connection = momo_agent.initialize(self.data, 8793)
        cfg_file = self.data / "profile/config.yaml"
        cfg = json.loads(cfg_file.read_text(encoding="utf-8"))
        cfg["model"] = {"provider": "agy", "default": "gemini-4-neon-high"}
        cfg_file.write_text(json.dumps(cfg), encoding="utf-8")
        # Ensure zero GEMINI_API_KEY / OPENAI_API_KEY in .env!
        (self.data / "profile/.env").write_text("# Zero API keys\n", encoding="utf-8")
        self.server_script = self.root / "smart_fake_acp.py"
        self.server_script.write_text(SMART_FAKE_ACP_SERVER, encoding="utf-8")

    def _client_factory(self, cwd: Path) -> AgyAcpClient:
        return AgyAcpClient(cwd=cwd, cmd_override=[sys.executable, "-u", str(self.server_script)])

    def test_oneshot_schema_repair_and_curator_url_integrity(self) -> None:
        pool = AgyAcpPool(client_factory=self._client_factory)
        self.addCleanup(pool.close)
        runner = AgyOneshotRunner(self.data, pool=pool, model="gemini-4-hydrogen-medium")

        schema = {
            "type": "object",
            "properties": {"greeting": {"type": "string"}, "count": {"type": "integer"}},
            "required": ["greeting", "count"],
            "additionalProperties": False,
        }
        resp = runner.complete(OneshotRequest(prompt="REPAIR_ONCE_TEST", json_schema=schema))
        self.assertEqual(resp.structured, {"greeting": "repaired", "count": 3})

        with self.assertRaises(ValueError):
            runner.complete(OneshotRequest(prompt="ALWAYS_BAD_JSON", json_schema=schema))

        # Curator loop verifies URL integrity: keeps discovered URL, drops hallucinated URL!
        discovered: set[str] = set()
        raw = run_agy_curator_loop(
            self.data,
            "Curate reading",
            "CURATOR_FLOW",
            search_fn=lambda q, lim: {
                "data": {"web": [{"title": "Verified Article", "url": "https://verified.example.com/post-1", "description": "desc"}]}
            },
            extract_fn=lambda urls, lim: {"results": []},
            discovered_urls=discovered,
            url_validator=interest_reading.is_valid_direct_url,
            pool=pool,
        )
        parsed = json.loads(raw)
        urls = [it["url"] for it in parsed["related_reading"]]
        self.assertEqual(urls, ["https://verified.example.com/post-1"])
        self.assertIn("https://verified.example.com/post-1", discovered)

    def test_triage_worker_escalation_and_dream_host_commit(self) -> None:
        pool = AgyAcpPool(client_factory=self._client_factory)
        self.addCleanup(pool.close)

        # 1. Ambient triage decisions
        triage = AgyTriageRunner(self.data, pool=pool)
        dec_reply = triage.evaluate(kind="transcripts", text="TRIAGE_REPLY 明天三点评审")
        self.assertEqual(dec_reply.decision, "reply")
        self.assertIn("评审", dec_reply.reply_text)

        dec_dep = triage.evaluate(kind="transcripts", text="TRIAGE_DEPOSIT 背景更新")
        self.assertEqual(dec_dep.decision, "deposit")
        self.assertEqual(dec_dep.deposit_note["path"], "projects/agy.md")

        # 2. Isolated worktree Worker escalates external `git push` into `momo-choices`
        worker = AgyWorkerRunner(self.data, client_factory=self._client_factory)
        wres = worker.run_task(title="推送检查", scope="TRIGGER_ESCALATION_OUTSIDE")
        self.assertEqual(wres.status, "completed")
        self.assertTrue(wres.worktree_path.is_dir())
        self.assertEqual(len(wres.escalations), 1)
        self.assertIn("```momo-choices", wres.reply_text)
        self.assertIn("git push origin main", wres.reply_text)

        # 3. Dream proposal path traversal validation
        with self.assertRaises(ValueError):
            validate_dream_proposal({"op": "notebook", "args": {"action": "write", "path": "../escape.md", "content": "x"}})
        with self.assertRaises(ValueError):
            validate_dream_proposal({"op": "shell", "args": {"cmd": "rm -rf /"}})

        # 4. Dream end-to-end: read-only ACP -> structured proposals -> host MoMoMemory atomic commit + voiceprint auto-link + receipt verification!
        from voiceprint_store import init_voiceprint_schema

        ctx_store = ContextStore(self.data / "context")
        try:
            init_voiceprint_schema(ctx_store.db)
            ctx_store.db.execute(
                "INSERT INTO voice_profiles(id, name, is_owner, memory_file, created_at, updated_at) VALUES(?,?,?,?,?,?)",
                ("vp-alice", "Alice", 0, None, 1000.0, 1000.0),
            )
            ctx_store.db.commit()
        finally:
            ctx_store.close()

        dream = AgyDreamRunner(self.data, pool=pool)
        sid = "momo-review-test-agy-1"
        output = dream.run(sid, "MOMO_MEMORY_REVIEW\n整理 Alice 和 AGY 进展")
        receipt = json.loads(output)
        self.assertEqual(receipt["memory_review"]["outcome"], "updated")

        mem = MoMoMemory(self.data)
        self.assertTrue((mem.memories_dir / "people/alice.md").is_file())
        self.assertIn("Alice", (mem.memories_dir / "people/alice.md").read_text(encoding="utf-8"))
        self.assertIn("AGY 后端", (mem.memories_dir / "MEMORY.md").read_text(encoding="utf-8"))

        # Verify voiceprint auto-link fired!
        ctx_store2 = ContextStore(self.data / "context")
        try:
            row = ctx_store2.db.execute("SELECT memory_file FROM voice_profiles WHERE id='vp-alice'").fetchone()
            self.assertEqual(row["memory_file"], "people/alice.md")
        finally:
            ctx_store2.close()

    async def test_agy_gateway_full_http_sse_roundtrip_without_api_key(self) -> None:
        api_key = (self.data / "api-key").read_text(encoding="utf-8").strip()
        headers = {"Authorization": f"Bearer {api_key}"}

        env_clean = {k: v for k, v in os.environ.items() if "API_KEY" not in k}
        gw = AgyGateway(
            self.data,
            self.connection,
            python_executable=Path(sys.executable),
            base_env=env_clean,
            client_factory=self._client_factory,
            manage_acp=True,
        )
        server = TestServer(gw.create_app())
        client = TestClient(server)
        await client.start_server()
        try:
            # 1. /health and /v1/capabilities
            h = await client.get("/health")
            self.assertEqual(h.status, 200)
            h_json = await h.json()
            self.assertEqual(h_json["status"], "ok")
            self.assertEqual(h_json["engine"], "agy")

            cap = await client.get("/v1/capabilities", headers=headers)
            self.assertEqual(cap.status, 200)
            cap_json = await cap.json()
            self.assertEqual(cap_json["platform"], "antigravity-acp")
            self.assertTrue(cap_json["features"]["runs_idempotency"]["supported"])

            # 2. Chat SSE roundtrip + WorkDetail activities
            op_id = str(uuid.uuid4())
            sse_resp = await client.post(
                "/momo/v1/conversation/messages",
                headers={**headers, "Accept": "text/event-stream"},
                json={"operation_id": op_id, "content": "帮我看下今天态势"},
            )
            self.assertEqual(sse_resp.status, 200)
            raw_sse = await sse_resp.text()
            self.assertIn("event: run.accepted", raw_sse)
            self.assertIn("event: message.committed", raw_sse)
            self.assertIn("Momo AGY 回复：帮我看下今天态势", raw_sse)
            self.assertIn("event: run.completed", raw_sse)

            # Verify WorkDetail exposes live tool activity recorded from ACP!
            works_resp = await client.get("/momo/v1/conversation/works", headers=headers)
            self.assertEqual(works_resp.status, 200)
            works = await works_resp.json()
            self.assertTrue(works["recent"])
            work_id = works["recent"][0]["id"]
            detail_resp = await client.get(f"/momo/v1/conversation/work/{work_id}", headers=headers)
            self.assertEqual(detail_resp.status, 200)
            detail = await detail_resp.json()
            self.assertEqual(detail["turn_count"], 1)
            self.assertGreaterEqual(len(detail["activities"]), 1)
            self.assertEqual(detail["activities"][0]["title"], "momo-cli situation")

            # 3. /v1/runs recording summary oneshot roundtrip
            run_post = await client.post(
                "/v1/runs",
                headers={**headers, "Idempotency-Key": str(uuid.uuid4())},
                json={"session_id": "momo-summary-test1", "input": "MOMO_RECORDING_SUMMARY\n测试录音"},
            )
            self.assertEqual(run_post.status, 202)
            run_id = (await run_post.json())["run_id"]
            for _ in range(40):
                st = await (await client.get(f"/v1/runs/{run_id}", headers=headers)).json()
                if st["status"] in ("completed", "failed"):
                    break
                await asyncio.sleep(0.05)
            self.assertEqual(st["status"], "completed")
            self.assertIn("项目进度复盘", st["output"])

            # 4. /v1/runs Dream memory review roundtrip via AgyGateway
            dream_post = await client.post(
                "/v1/runs",
                headers={**headers, "Idempotency-Key": str(uuid.uuid4())},
                json={"session_id": "momo-review-gw-1", "input": "MOMO_MEMORY_REVIEW\n整理今天记忆"},
            )
            self.assertEqual(dream_post.status, 202)
            dream_run_id = (await dream_post.json())["run_id"]
            for _ in range(40):
                dst = await (await client.get(f"/v1/runs/{dream_run_id}", headers=headers)).json()
                if dst["status"] in ("completed", "failed"):
                    break
                await asyncio.sleep(0.05)
            self.assertEqual(dst["status"], "completed")
            self.assertIn("updated", dst["output"])

            # 5. Proactive ambient triage via BridgeStore trigger
            gw.bridge.enqueue_trigger(
                trigger_id="momo:transcript:src-1:rev1",
                kind="transcripts",
                thread_id="transcript:src-1:s0",
                message_id="transcript:src-1:rev1",
                source_id="src-1",
                title="讨论评审",
                actor_id="recorder",
                actor_name="MoMo Recorder",
                addressed=False,
                human=False,
                observed=True,
                text="TRIAGE_DEPOSIT 项目背景沉淀",
            )
            gw._trigger_wakeup.set()
            for _ in range(40):
                pro = await (await client.get("/momo/v1/proactive", headers=headers)).json()
                if pro["decisions"]:
                    break
                await asyncio.sleep(0.05)
            self.assertEqual(pro["engine"], "agy")
            self.assertEqual(pro["decisions"][0]["decision"], "deposit")
            self.assertTrue((MoMoMemory(self.data).memories_dir / "projects/agy.md").is_file())
        finally:
            await client.close()


if __name__ == "__main__":
    unittest.main()

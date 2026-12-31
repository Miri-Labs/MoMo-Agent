"""Tests for MoMo task anti-silence hemostasis and task closure ledger (v3).

Covers:
1. Named failure summaries with preserved stage progress, worktree files, and resume momo-choices card.
2. Direct POST /work/{id}/retry in 'resume' (preserves worktree) and 'fresh' modes.
3. Gateway restart recovery merging orphaned active chat runs into interrupted work_records + recovery card.
4. Single-nudge guard against premature completion without momo_complete_task (recovery + honest incomplete downgrade).
5. Explicit scheduled task failure notification to chat (vs silent proactive inferred failure).
6. Persistent daily ledger query via momo_manage_worker(op='digest').
7. Unresolved momo-choices attention tracking, same-topic superseding, and POST /work/{id}/dismiss-attention.
"""
from __future__ import annotations

import asyncio
import json
from pathlib import Path
import sys
import tempfile
import threading
import time
import unittest
import uuid

from aiohttp.test_utils import TestClient, TestServer

RUNTIME_DIR = Path(__file__).resolve().parents[2] / "Apps/MacApp/Runtime"
CONTEXT_DIR = Path(__file__).resolve().parents[2] / "Apps/MacApp/Context"
for p in (RUNTIME_DIR, CONTEXT_DIR):
    if str(p) not in sys.path:
        sys.path.insert(0, str(p))

from backends.agy.acp_client import AcpTurnResult
from backends.agy.gateway import AgyGateway
from backends.agy.triage import AgyWorkerRunner, WorkerCompletionChannel, WorkerTrace
from momo_choices_parser import extract_momo_choices_blocks


class _FakeNudgeClient:
    """Minimal fake ACP client for testing AgyWorkerRunner single-nudge completion guard."""

    def __init__(self, *, submit_on_nudge: bool, channel: WorkerCompletionChannel, raise_on_nudge: Exception | None = None) -> None:
        self.submit_on_nudge = submit_on_nudge
        self.channel = channel
        self.raise_on_nudge = raise_on_nudge
        self.prompts: list[str] = []
        self.closed = False

    def start(self) -> None:
        return None

    def initialize(self, timeout: float = 30.0) -> None:
        return None

    def new_session(self, cwd: Path, **kwargs) -> str:
        return "sid-nudge-test"

    def set_session_model(self, sid: str, model: str, timeout: float = 30.0) -> None:
        return None

    def prompt(self, sid: str, text: str, **kwargs) -> AcpTurnResult:
        self.prompts.append(text)
        if len(self.prompts) == 1:
            return AcpTurnResult(text="初步查证结果：已核对主链路。", stop_reason="end_turn")
        if self.raise_on_nudge is not None:
            raise self.raise_on_nudge
        if self.submit_on_nudge:
            self.channel.submit(status="completed", summary="已核实并正式提交结案包。")
            return AcpTurnResult(text="已提交结案。", stop_reason="end_turn")
        return AcpTurnResult(text="补充说明但仍未调用工具。", stop_reason="end_turn")

    def close_session(self, sid: str, timeout: float = 3.0) -> None:
        return None

    def close(self) -> None:
        self.closed = True


class TaskClosureTests(unittest.TestCase):
    def setUp(self) -> None:
        import momo_agent

        self._tmp = tempfile.TemporaryDirectory()
        self.data = Path(self._tmp.name) / "agent"
        self.data.mkdir(parents=True, exist_ok=True)
        self.conn = momo_agent.initialize(self.data, 8793)
        self.token = (self.data / "api-key").read_text(encoding="utf-8").strip()
        self.headers = {"Authorization": f"Bearer {self.token}", "X-MoMo-Device": "local"}

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _make_gateway(self, *, client_factory=None) -> AgyGateway:
        return AgyGateway(
            self.data,
            self.conn,
            python_executable=Path(sys.executable),
            base_env={},
            manage_acp=False,
            client_factory=client_factory,
        )

    def test_single_nudge_recovers_missing_complete_task_and_downgrades_when_unsubmitted(self) -> None:
        mcp = [{"type": "http", "name": "momo", "url": "http://127.0.0.1:1/mcp"}]

        # Case A: worker forgets momo_complete_task on turn 1, submits on the single host nudge -> completed
        chan_a = WorkerCompletionChannel(allow_silent_drop=False)
        fake_a = _FakeNudgeClient(submit_on_nudge=True, channel=chan_a)
        runner_a = AgyWorkerRunner(
            self.data,
            client_factory=lambda _cwd: fake_a,
            mcp_servers=mcp,
            timeout=120.0,
        )
        res_a = runner_a.run_task(
            ticket_id="agy-chat-nudge-ok",
            title="核验补全测试",
            scope="核验单次 nudge",
            is_explicit_chat=True,
            reply_channel=chan_a,
        )
        self.assertEqual(len(fake_a.prompts), 2)
        self.assertIn("momo_complete_task", fake_a.prompts[1])
        self.assertEqual(res_a.status, "completed")
        self.assertTrue(res_a.used_complete_tool)
        self.assertEqual(res_a.summary, "已核实并正式提交结案包。")

        # Case B: worker ignores the single nudge too -> stops (no loop), preserves turn 1 output, marks incomplete
        chan_b = WorkerCompletionChannel(allow_silent_drop=False)
        fake_b = _FakeNudgeClient(submit_on_nudge=False, channel=chan_b)
        runner_b = AgyWorkerRunner(
            self.data,
            client_factory=lambda _cwd: fake_b,
            mcp_servers=mcp,
            timeout=120.0,
        )
        res_b = runner_b.run_task(
            ticket_id="agy-chat-nudge-inc",
            title="未收口降级测试",
            scope="核验降级",
            is_explicit_chat=True,
            reply_channel=chan_b,
        )
        self.assertEqual(len(fake_b.prompts), 2)
        self.assertEqual(res_b.status, "incomplete")
        self.assertFalse(res_b.used_complete_tool)
        self.assertIn("初步查证结果", res_b.summary)

        # Case C: transient TimeoutError during the single nudge degrades cleanly to incomplete (preserves turn 1)
        chan_c = WorkerCompletionChannel(allow_silent_drop=False)
        fake_c = _FakeNudgeClient(submit_on_nudge=False, channel=chan_c, raise_on_nudge=TimeoutError("nudge_timeout"))
        runner_c = AgyWorkerRunner(
            self.data,
            client_factory=lambda _cwd: fake_c,
            mcp_servers=mcp,
            timeout=120.0,
        )
        res_c = runner_c.run_task(
            ticket_id="agy-chat-nudge-timeout",
            title="超时保留测试",
            scope="核验 nudge 超时不丢一轮结果",
            is_explicit_chat=True,
            reply_channel=chan_c,
        )
        self.assertEqual(len(fake_c.prompts), 2)
        self.assertEqual(res_c.status, "incomplete")
        self.assertIn("初步查证结果", res_c.summary)

    def test_restart_recovery_attention_digest_dismiss_and_choice_superseding(self) -> None:
        async def _run() -> None:
            gw = self._make_gateway()
            now = time.time()

            # Seed 2 orphaned active explicit runs before startup (one with preserved workspace file).
            ws1 = gw.dsh_work_dir / "agy-chat-orphan1"
            ws1.mkdir(parents=True, exist_ok=True)
            (ws1 / "partial_eval.json").write_text('{"eer": 0.0522}', encoding="utf-8")
            with gw.bridge.db:
                gw.bridge.db.execute(
                    "INSERT INTO chat_runs(run_id, operation_id, session_id, work_id, title, status, ticket_id, intent, cancellable, created_at, updated_at) "
                    "VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                    ("run-orp-1", None, gw.store.identity["root"], "work-orp-1", "声纹榜单评测", "started", "agy-chat-orphan1", "new", 1, now - 300, now - 60),
                )
                gw.bridge.db.execute(
                    "INSERT INTO chat_runs(run_id, operation_id, session_id, work_id, title, status, ticket_id, intent, cancellable, created_at, updated_at) "
                    "VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                    ("run-orp-2", None, gw.store.identity["root"], "work-orp-2", "欧莱雅大纲对比", "started", "agy-chat-orphan2", "new", 1, now - 200, now - 30),
                )
                # Seed a plain quick-chat orphan (no ticket_id) and a cancel_requested orphan:
                # neither should pollute work_records or the merged recovery card.
                gw.bridge.db.execute(
                    "INSERT INTO chat_runs(run_id, operation_id, session_id, work_id, title, status, ticket_id, intent, cancellable, created_at, updated_at) "
                    "VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                    ("run-quick-orphan", None, gw.store.identity["root"], "work-quick", "今天天气", "started", None, "new", 1, now - 150, now - 25),
                )
                gw.bridge.db.execute(
                    "INSERT INTO chat_runs(run_id, operation_id, session_id, work_id, title, status, ticket_id, intent, cancellable, cancel_requested, created_at, updated_at) "
                    "VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                    ("run-cancelling", None, gw.store.identity["root"], "work-cancel", "正在取消任务", "started", "agy-chat-cancelling", "new", 1, 1, now - 120, now - 20),
                )
                # Also seed a completed work_record so digest sees it cleanly.
                gw.bridge.upsert_work_record(
                    {
                        "ticket_id": "agy-chat-done1",
                        "title": "圣水洞营业状态核查",
                        "status": "completed",
                        "origin_kind": "chat",
                        "origin_label": "对话派发",
                        "summary": "4 家店均正常营业",
                        "attachments": [{"name": "路线建议.md"}],
                        "created_at": now - 600,
                        "ended_at": now - 500,
                        "updated_at": now - 500,
                    }
                )

            app = gw.create_app()
            async with TestServer(app) as server, TestClient(server) as client:
                # 1. Restart recovery must emit 1 merged message with multi-select choice card and persist interrupted work_records.
                msgs = gw.store.db.execute("SELECT id, content FROM messages WHERE role='assistant' ORDER BY seq ASC").fetchall()
                self.assertEqual(len(msgs), 1)
                recovery_msg = msgs[0]
                self.assertIn("2 项任务", recovery_msg["content"])
                cards = extract_momo_choices_blocks(recovery_msg["content"])
                self.assertEqual(len(cards), 1)
                self.assertEqual(cards[0]["kind"], "choice")
                self.assertTrue(cards[0]["multi"])
                self.assertEqual(len(cards[0]["options"]), 2)

                rec1 = gw.bridge.get_work_record("agy-chat-orphan1")
                self.assertIsNotNone(rec1)
                self.assertEqual(rec1["status"], "interrupted")
                self.assertEqual(rec1["message_id"], recovery_msg["id"])
                # Notified worker runs clear chat_runs.error symmetrically; quick-chat orphan keeps gateway_restarted; cancelling settles cancelled.
                for rid in ("run-orp-1", "run-orp-2"):
                    r = gw.bridge.db.execute("SELECT status, error FROM chat_runs WHERE run_id=?", (rid,)).fetchone()
                    self.assertEqual(r["status"], "failed")
                    self.assertIsNone(r["error"])
                r_quick = gw.bridge.db.execute("SELECT status, error FROM chat_runs WHERE run_id='run-quick-orphan'").fetchone()
                self.assertEqual(r_quick["status"], "failed")
                self.assertEqual(r_quick["error"], "gateway_restarted")
                r_cancel = gw.bridge.db.execute("SELECT status, error FROM chat_runs WHERE run_id='run-cancelling'").fetchone()
                self.assertEqual(r_cancel["status"], "cancelled")
                self.assertIsNone(r_cancel["error"])
                self.assertIsNone(gw.bridge.get_work_record("agy-chat-cancelling"))

                # 2. Add two standalone unresolved momo-choices cards with the SAME topic; only the newer one should surface.
                older_card = json.dumps(
                    {"id": "snd-v1", "kind": "decision", "topic": "notify_sound", "title": "试听旧版提示音？", "reply": "采用旧版", "options": [{"id": "proceed", "label": "推进", "reply": "采用旧版"}]},
                    ensure_ascii=False,
                )
                newer_card = json.dumps(
                    {"id": "snd-v2", "kind": "decision", "topic": "notify_sound", "title": "采用 06 团子轻蹦？", "reply": "合入 PR #534", "options": [{"id": "proceed", "label": "推进", "reply": "合入 PR #534"}]},
                    ensure_ascii=False,
                )
                gw.store.append_assistant("test:choice-old", f"第一版提示音：\n\n```momo-choices\n{older_card}\n```", now - 20)
                newer_mid = gw.store.append_assistant("test:choice-new", f"第二版提示音：\n\n```momo-choices\n{newer_card}\n```", now - 10)

                # 3. GET /works returns attention (2 interrupted + 1 newer choice = 3) and recent (includes completed).
                works_resp = await client.get("/momo/v1/conversation/works", headers=self.headers)
                self.assertEqual(works_resp.status, 200)
                works = await works_resp.json()
                att_ids = [w["id"] for w in works["attention"]]
                self.assertIn("superagent:agy-chat-orphan1", att_ids)
                self.assertIn("superagent:agy-chat-orphan2", att_ids)
                self.assertIn(f"choice:{newer_mid}:snd-v2", att_ids)
                self.assertFalse(any("snd-v1" in x for x in att_ids), f"Older same-topic card leaked: {att_ids}")
                orp1 = next(w for w in works["attention"] if w["id"] == "superagent:agy-chat-orphan1")
                self.assertTrue(orp1["worktree_has_files"])
                self.assertEqual(orp1["message_id"], recovery_msg["id"])

                # 4. Work detail exposes worktree_files, message_id, and can_resume=True.
                detail_resp = await client.get("/momo/v1/conversation/work/superagent:agy-chat-orphan1", headers=self.headers)
                self.assertEqual(detail_resp.status, 200)
                detail = await detail_resp.json()
                self.assertEqual(detail["status"], "interrupted")
                self.assertTrue(detail["can_resume"])
                self.assertEqual(detail["message_id"], recovery_msg["id"])
                self.assertIn("partial_eval.json", detail["worktree_files"])

                # 5. momo_manage_worker(op='digest') returns persistent ledger even without memory cache.
                digest = gw._mcp_manage_chat_worker({"op": "digest", "hours": 24})
                self.assertTrue(digest["ok"])
                self.assertEqual(digest["counts"]["attention"], 3)
                self.assertEqual(digest["counts"]["completed"], 1)
                self.assertEqual(digest["completed"][0]["title"], "圣水洞营业状态核查")

                # 6. Dismissing attention removes the item immediately from GET /works.
                dis_resp = await client.post(
                    f"/momo/v1/conversation/work/choice:{newer_mid}:snd-v2/dismiss-attention",
                    headers=self.headers,
                    json={"operation_id": str(uuid.uuid4())},
                )
                self.assertEqual(dis_resp.status, 200)
                works_after = await (await client.get("/momo/v1/conversation/works", headers=self.headers)).json()
                self.assertFalse(any("snd-v2" in w["id"] for w in works_after["attention"]))
                self.assertEqual(len(works_after["attention"]), 2)

                # 7. Calling _notify_restarted_orphans again with same rows is idempotent (no duplicate chat bubble).
                before_count = gw.store.db.execute("SELECT COUNT(*) FROM messages").fetchone()[0]
                gw._notify_restarted_orphans(
                    gw.bridge.db.execute("SELECT * FROM chat_runs WHERE run_id IN ('run-orp-1','run-orp-2')").fetchall(),
                    now=time.time(),
                )
                after_count = gw.store.db.execute("SELECT COUNT(*) FROM messages").fetchone()[0]
                self.assertEqual(before_count, after_count)

        asyncio.run(_run())

    def test_named_failure_and_resume_retry_preserves_worktree_and_scheduled_failure_notifies(self) -> None:
        async def _run() -> None:
            observed_cwds: list[Path] = []
            seen_files_on_resume: list[bool] = []
            gate = threading.Event()
            worker_started = threading.Event()

            class _ResumeAwareClient:
                alive = True

                def __init__(self, cwd: Path) -> None:
                    self.cwd = cwd

                def start(self) -> None:
                    return None

                def initialize(self, timeout: float = 30.0) -> None:
                    return None

                def new_session(self, cwd: Path, **kwargs) -> str:
                    observed_cwds.append(cwd)
                    seen_files_on_resume.append((cwd / "lombardgrid.json").is_file())
                    worker_started.set()
                    return "sid-resume"

                def set_session_model(self, sid: str, model: str, timeout: float = 30.0) -> None:
                    return None

                def prompt(self, sid: str, text: str, **kwargs) -> AcpTurnResult:
                    if "[后台子线程结案交接" in text:
                        return AcpTurnResult(text="续跑完成啦，GSC Short 评测结果已更新。", stop_reason="end_turn")
                    gate.wait(timeout=5.0)
                    for ch in list(gw._worker_reply_channels.values()):
                        ch.submit(status="completed", summary="已续跑完成 GSC Short 评测。")
                    return AcpTurnResult(text="已续跑完成 GSC Short。", stop_reason="end_turn")

                def close_session(self, sid: str, timeout: float = 3.0) -> None:
                    return None

                def close(self) -> None:
                    return None

            gw = self._make_gateway(client_factory=lambda cwd: _ResumeAwareClient(cwd))
            app = gw.create_app()
            async with TestServer(app) as server, TestClient(server) as client:
                # Simulate a failed worker with a preserved artifact file and trace activity.
                orig_tid = "agy-chat-vp-fail"
                ws = gw.dsh_work_dir / orig_tid
                ws.mkdir(parents=True, exist_ok=True)
                (ws / "lombardgrid.json").write_text('{"eer": 0.0522}', encoding="utf-8")
                trace = WorkerTrace(ticket_id=orig_tid, worktree_path=str(ws))
                trace.bump_turn(1)
                trace.record_acp_update(
                    {"sessionUpdate": "tool_call", "toolCallId": "c1", "title": "运行 lombardgrid 声纹评测", "status": "completed"},
                    cli_path="",
                )
                gw._record_worker_trace(orig_tid, trace)

                files, progress_note = gw._summarize_stage_progress(ws, trace, duration_s=3780)
                self.assertIn("lombardgrid.json", files)
                self.assertIn("lombardgrid", progress_note)
                self.assertIn("63 分钟", progress_note)
                self.assertNotIn("步", progress_note)

                handoff_prompt = gw._build_handoff_prompt(
                    {
                        "origin_kind": "chat",
                        "title": "声纹模型实跑榜单",
                        "status": "completed",
                        "step_count": 140,
                        "duration_s": 63,
                        "summary": "已完成评测。",
                    }
                )
                self.assertIn("耗时 63 秒", handoff_prompt)
                self.assertNotIn("140 步", handoff_prompt)
                self.assertNotIn("140", handoff_prompt)

                resume_card = gw._build_resume_choices_card(
                    ticket_id=orig_tid,
                    title="声纹模型实跑榜单",
                    has_artifacts=True,
                    worktree_path=str(ws),
                )
                self.assertEqual(resume_card["options"][0]["id"], "resume")
                self.assertEqual(resume_card["options"][1]["id"], "fresh")

                gw.bridge.upsert_work_record(
                    {
                        "ticket_id": orig_tid,
                        "title": "声纹模型实跑榜单",
                        "status": "failed",
                        "origin_kind": "chat",
                        "origin_label": "对话派发",
                        "scope": "用 ReDimNet 实跑 OpenSVBench",
                        "summary": f"请求超时 · {progress_note}",
                        "workspace_path": str(ws),
                        "created_at": time.time() - 3780,
                        "ended_at": time.time() - 10,
                        "updated_at": time.time() - 10,
                    }
                )

                # Retry in 'resume' mode must reuse the exact original worktree dir and dismiss old attention!
                retry_op = str(uuid.uuid4())
                retry_resp = await client.post(
                    f"/momo/v1/conversation/work/superagent:{orig_tid}/retry",
                    headers=self.headers,
                    json={"operation_id": retry_op, "mode": "resume"},
                )
                self.assertEqual(retry_resp.status, 200)
                payload = await retry_resp.json()
                self.assertTrue(payload["retried"])
                self.assertEqual(payload["mode"], "resume")
                new_tid = payload["ticket_id"]

                # Wait for worker to enter new_session (still blocked on gate so concurrency checks exercise live state).
                deadline = time.monotonic() + 5.0
                while not worker_started.is_set() and time.monotonic() < deadline:
                    await asyncio.sleep(0.02)
                self.assertTrue(observed_cwds, "Resumed worker did not start")
                self.assertEqual(observed_cwds[0].resolve(), ws.resolve())
                self.assertTrue(seen_files_on_resume[0], "Resumed worker must see preserved lombardgrid.json")

                # Duplicate retry with the SAME operation_id must be idempotent (no second worker or ack).
                dup_resp = await client.post(
                    f"/momo/v1/conversation/work/superagent:{orig_tid}/retry",
                    headers=self.headers,
                    json={"operation_id": retry_op, "mode": "resume"},
                )
                self.assertEqual(dup_resp.status, 200)
                dup_payload = await dup_resp.json()
                self.assertTrue(dup_payload.get("duplicate"))
                self.assertEqual(dup_payload["ticket_id"], new_tid)
                self.assertEqual(len(observed_cwds), 1)

                # Concurrent resume retry with a DIFFERENT operation_id targeting the same active worktree must return 409.
                conflict_resp = await client.post(
                    f"/momo/v1/conversation/work/superagent:{orig_tid}/retry",
                    headers=self.headers,
                    json={"operation_id": str(uuid.uuid4()), "mode": "resume"},
                )
                self.assertEqual(conflict_resp.status, 409)

                # Release the worker and verify full E2E handoff delivery to the chat stream (NO 410 gone!).
                gate.set()
                if gw._worker_tasks:
                    await asyncio.gather(*list(gw._worker_tasks))
                delivered_msgs = gw.store.db.execute(
                    "SELECT id, content FROM messages WHERE role='assistant' ORDER BY seq ASC"
                ).fetchall()
                self.assertTrue(
                    any("GSC Short" in str(m["content"]) for m in delivered_msgs),
                    f"Retried worker handoff did not land in chat messages: {[m['content'] for m in delivered_msgs]}",
                )
                new_rec = gw.bridge.get_work_record(new_tid)
                self.assertIsNotNone(new_rec)
                self.assertEqual(new_rec["status"], "completed")
                self.assertTrue(new_rec["message_id"])
                retry_run_row = gw.bridge.db.execute("SELECT status FROM chat_runs WHERE ticket_id=?", (new_tid,)).fetchone()
                self.assertIsNotNone(retry_run_row)
                self.assertEqual(retry_run_row["status"], "completed")

                # Old failed item must be dismissed from attention immediately.
                works = await (await client.get("/momo/v1/conversation/works", headers=self.headers)).json()
                self.assertFalse(any(w["id"] == f"superagent:{orig_tid}" for w in works["attention"]))

                # Also verify scheduled task failure sends named chat notification + retry card!
                sched_tid = "agy-sched-boom"
                sched_ws = gw.dsh_work_dir / sched_tid
                sched_ws.mkdir(parents=True, exist_ok=True)

                class _FailingClient:
                    def start(self) -> None:
                        return None

                    def initialize(self, timeout: float = 30.0) -> None:
                        raise RuntimeError("scheduled_boom")

                    def new_session(self, cwd: Path, **kwargs) -> str:
                        raise RuntimeError("scheduled_boom")

                    def close(self) -> None:
                        return None

                gw._client_factory = lambda _cwd: _FailingClient()
                await gw._run_proactive_worker(
                    ticket_id=sched_tid,
                    title="每日梦境归档",
                    scope="归档梦境",
                    context_text="",
                    source_id=None,
                    thread_id="scheduled:s1:2026-12-31",
                    now_iso="2026-12-31T10:00:00Z",
                    worktree_dir=sched_ws,
                    channel_id="scheduled:s1:2026-12-31",
                )
                sched_msgs = gw.store.db.execute(
                    "SELECT content FROM messages WHERE source_key=?",
                    (f"superagent:agy-sched-fail-{sched_tid}",),
                ).fetchall()
                self.assertEqual(len(sched_msgs), 1)
                self.assertIn("每日梦境归档", sched_msgs[0]["content"])
                sched_cards = extract_momo_choices_blocks(sched_msgs[0]["content"])
                self.assertEqual(len(sched_cards), 1)
                self.assertEqual(sched_cards[0]["kind"], "decision")

                # Verify 'fresh' retry uses a clean new worktree (does NOT carry over lombardgrid.json) and completes cleanly.
                observed_cwds.clear()
                seen_files_on_resume.clear()
                worker_started.clear()
                gate.set()
                gw._client_factory = lambda cwd: _ResumeAwareClient(cwd)
                fresh_resp = await client.post(
                    f"/momo/v1/conversation/work/superagent:{orig_tid}/retry",
                    headers=self.headers,
                    json={"operation_id": str(uuid.uuid4()), "mode": "fresh"},
                )
                self.assertEqual(fresh_resp.status, 200)
                if gw._worker_tasks:
                    await asyncio.gather(*list(gw._worker_tasks))
                self.assertTrue(observed_cwds, "Fresh retry worker did not start")
                self.assertNotEqual(observed_cwds[0].resolve(), ws.resolve())
                self.assertFalse(seen_files_on_resume[0], "Fresh retry must start in a clean worktree")

                # Verify proactive inferred failure remains silent in chat (no spam bubble).
                pro_tid = "agy-pro-boom"
                pro_ws = gw.dsh_work_dir / pro_tid
                pro_ws.mkdir(parents=True, exist_ok=True)
                gw._client_factory = lambda _cwd: _FailingClient()
                before_pro_msgs = gw.store.db.execute("SELECT COUNT(*) FROM messages").fetchone()[0]
                await gw._run_proactive_worker(
                    ticket_id=pro_tid,
                    title="后台主动巡检",
                    scope="巡检",
                    context_text="",
                    source_id=None,
                    thread_id="proactive:p1",
                    now_iso="2026-12-31T10:05:00Z",
                    worktree_dir=pro_ws,
                    channel_id="proactive:p1",
                )
                after_pro_msgs = gw.store.db.execute("SELECT COUNT(*) FROM messages").fetchone()[0]
                self.assertEqual(before_pro_msgs, after_pro_msgs)

        asyncio.run(_run())


if __name__ == "__main__":
    unittest.main()

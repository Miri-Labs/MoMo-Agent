"""Unit tests for MIND.md Theory-of-Mind layer and ScheduledTask-backed Horizon Review."""
from __future__ import annotations

import asyncio
from contextlib import closing
import datetime as dt
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Apps/MacApp/Context"))
sys.path.insert(0, str(ROOT / "Apps/MacApp/Runtime"))

import context_store
import horizon_review
import life_context
import life_pulse
import memory_graph
import memory_review
import momo_cli
import momo_memory
import morning_briefing
import scheduled_tasks
import superagent_gateway
from backends.agy.gateway import AgyGateway
from backends.agy.triage import WorkerResult


class MindStateAndHorizonReviewTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="momo-horizon-test-")
        self.data = Path(self._tmp.name)
        (self.data / "memories").mkdir(parents=True, exist_ok=True)
        (self.data / "context").mkdir(parents=True, exist_ok=True)
        (self.data / "runtime").mkdir(parents=True, exist_ok=True)
        (self.data / "superagent").mkdir(parents=True, exist_ok=True)
        (self.data / "api-key").write_text("test-api-key", encoding="utf-8")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _make_connection(self) -> dict[str, object]:
        return {
            "assistant_id": "test-assistant",
            "instance_id": "test-instance",
            "host": "127.0.0.1",
            "port": 18789,
            "base_url": "http://127.0.0.1:18789",
            "api_key": "test-api-key",
            "model": "momo-agent",
            "session_key": "momo:main",
        }

    def _make_gateway(self, *, agy: bool = False):
        if agy:
            from backends.agy.acp_client import AcpError

            class _FallbackMainClient:
                alive = True

                def start(self, **kw):
                    return {}

                def new_session(self, **kw):
                    raise AcpError("hermetic test fallback")

                def close(self):
                    self.alive = False

            return AgyGateway(
                self.data,
                self._make_connection(),
                python_executable=Path(sys.executable),
                base_env=dict(os.environ),
                client_factory=lambda _cwd: _FallbackMainClient(),
                manage_acp=False,
            )
        return superagent_gateway.SuperAgentGateway(
            self.data,
            self._make_connection(),
            python_executable=Path(sys.executable),
            base_env=dict(os.environ),
            manage_dsh=False,
        )

    def _seed_context_db(self) -> Path:
        ctx_dir = self.data / "context"
        with closing(context_store.ContextStore(ctx_dir)) as store:
            with store.write():
                store.db.execute(
                    """CREATE TABLE IF NOT EXISTS connector_items (
                           id TEXT PRIMARY KEY,
                           connector TEXT NOT NULL,
                           item_type TEXT NOT NULL,
                           thread_id TEXT NOT NULL DEFAULT '',
                           title TEXT NOT NULL DEFAULT '',
                           sender TEXT NOT NULL DEFAULT '',
                           channel TEXT NOT NULL DEFAULT '',
                           content TEXT NOT NULL DEFAULT '',
                           occurred_at REAL NOT NULL,
                           updated_at REAL NOT NULL,
                           metadata TEXT NOT NULL DEFAULT '{}'
                       )"""
                )
                store.db.execute(
                    """INSERT INTO voice_profiles(id, name, is_owner, aliases, memory_file, notes, created_at, updated_at)
                       VALUES(?, ?, ?, ?, ?, '', ?, ?)""",
                    ("vp-owner", "Alex Owner", 1, json.dumps(["Alex"]), None, 1700000000.0, 1700000000.0),
                )
                store.db.execute(
                    """INSERT INTO voice_profiles(id, name, is_owner, aliases, memory_file, notes, created_at, updated_at)
                       VALUES(?, ?, ?, ?, ?, '', ?, ?)""",
                    ("vp-colleague", "林明轩", 0, json.dumps(["明宣"]), "people/林明轩.md", 1700000000.0, 1700000000.0),
                )
        return ctx_dir / "context.sqlite"

    def test_mind_md_resolution_graph_recall_briefing_and_dream_injection(self) -> None:
        mem = momo_memory.MoMoMemory(self.data)
        for kwargs in (
            {"category": "note", "path": "MIND.md"},
            {"category": "note", "path": "mind"},
            {"category": "mind"},
            {"category": "note", "slug": "MIND"},
        ):
            kind, slug, rel, full = mem.resolve_notebook_target(**kwargs)
            self.assertEqual((kind, slug, rel, full), ("note", "MIND", "MIND.md", self.data / "memories" / "MIND.md"))

        mind_body = "# 第一人称心智快照\n\n- 正在等测试客户确认报价方案（2026-12-01）[[projects/alpha.md]]\n"
        mind_path = self.data / "memories" / "MIND.md"
        mind_path.write_text(mind_body, encoding="utf-8")
        # Backdate MIND.md > 7 days to verify morning_briefing still includes it via dedicated slot
        old_ts = 1700000000.0
        os.utime(mind_path, (old_ts, old_ts))

        proj_dir = self.data / "memories" / "projects"
        proj_dir.mkdir(parents=True, exist_ok=True)
        (proj_dir / "alpha.md").write_text("# Alpha 项目\n状态：进行中\n报价方案等待客户拍板。\n", encoding="utf-8")

        # 1. Excluded from memory_graph entity nodes
        self.assertIn("MIND.md", memory_graph.INDEX_OR_EXCLUDED_PATHS)
        graph = memory_graph.read_memory_graph(self.data)
        nodes = graph.get("nodes") or {}
        node_paths = set(nodes.keys()) if isinstance(nodes, dict) else {n.get("path") for n in nodes if isinstance(n, dict)}
        self.assertNotIn("MIND.md", node_paths)

        # 2. Excluded from BM25 note recall duplication
        recalled = life_context.contextual_memory_recall(self.data, ["报价方案", "Alpha"], limit=4)
        self.assertTrue(all(h.get("path") != "MIND.md" for h in recalled if h.get("kind") == "note"))

        # 3. Linkified in briefing formatter
        linked = memory_review.format_briefing_chat_message("详见 `MIND.md` 与 `projects/alpha.md`")
        self.assertIn("momoagent://memory/MIND.md", linked)

        # 4. Dedicated mind_state in morning_briefing (even if mtime > 7d) and not duplicated in notes
        gw = self._make_gateway(agy=False)
        try:
            pack = morning_briefing.build_holistic_briefing_pack(self.data, gw.store.db)
            ev = json.loads(pack["evidence_json"])
            mind_entries = [x["mind_state"] for x in ev if isinstance(x, dict) and "mind_state" in x]
            self.assertEqual(len(mind_entries), 1)
            self.assertIn("正在等测试客户确认报价方案", mind_entries[0])
            note_names = [x.get("note") for x in ev if isinstance(x, dict) and "note" in x]
            self.assertNotIn("MIND.md", note_names)

            # 5. Dream memory review session injects live MIND.md directly alongside USER.md/MEMORY.md
            sys_prompt, _, _ = gw._build_memory_review_session("dream-test-session")
            self.assertIn("## MIND.md", sys_prompt)
            self.assertIn("正在等测试客户确认报价方案", sys_prompt)
        finally:
            gw.bridge.close()
            gw.store.db.close()

    def test_mind_md_hot_injected_with_safety_belt_in_pulse_and_agy(self) -> None:
        # > 2000 chars passes cleanly without tight truncation; > 8000 chars capped by defensive safety belt.
        mid_tail = "MID_MARKER_BEYOND_2000_CHARS"
        normal_mind = "# 心智快照\n\n" + ("- 等待关键合作方确认最终排期（2026-12-03）[[projects/beta.md]]\n" * 55) + f"- {mid_tail}\n"
        self.assertGreater(len(normal_mind), 2000)
        self.assertLess(len(normal_mind), momo_memory.MIND_HOT_MAX_CHARS)
        (self.data / "memories" / "MIND.md").write_text(normal_mind, encoding="utf-8")

        situation = {
            "clock": {
                "timestamp": 1796871000.0,
                "iso_local": "2026-12-10 10:30",
                "weekday_zh": "周四",
                "timezone": "Asia/Shanghai",
                "date": "2026-12-10",
                "time": "10:30",
            },
            "devices": {},
            "mobility_and_place": {},
            "body_and_sleep": {},
            "schedule": {},
            "concise_summary": "上午平稳",
        }
        brief = life_pulse.format_pulse_brief(situation, ["状态平稳"], data_dir=self.data, store=None)
        self.assertIn("[用户当前第一人称心智与挂念（MIND.md）]", brief)
        self.assertIn(mid_tail, brief)

        gw = self._make_gateway(agy=True)
        try:
            parts1 = gw._read_memory_snapshot_parts()
            self.assertIn("MIND.md", parts1["core_sections"])
            self.assertIn(mid_tail, parts1["core_sections"]["MIND.md"])
            self.assertNotIn("- `MIND.md` —", parts1["index_section"])

            # Pathological oversized MIND.md is bounded by MIND_HOT_MAX_CHARS safety belt
            (self.data / "memories" / "MIND.md").write_text("# 心智\n" + ("X" * 12000), encoding="utf-8")
            parts_big = gw._read_memory_snapshot_parts()
            self.assertLessEqual(len(parts_big["core_sections"]["MIND.md"]), momo_memory.MIND_HOT_MAX_CHARS + 32)

            # Resumed refresh propagates edits and explicit cleared notice on deletion
            (self.data / "memories" / "MIND.md").write_text("# 心智快照\n- 等设计团队给终稿（2026-12-10）\n", encoding="utf-8")
            parts2 = gw._read_memory_snapshot_parts()
            refresh = gw._build_resumed_memory_refresh(
                parts2,
                prev_fp=parts1["core_fp"],
                prev_section_fps=parts1["section_fps"],
            )
            self.assertIn("## MIND.md", refresh)
            self.assertIn("等设计团队给终稿", refresh)

            (self.data / "memories" / "MIND.md").unlink()
            parts3 = gw._read_memory_snapshot_parts()
            cleared = gw._build_resumed_memory_refresh(
                parts3,
                prev_fp=parts2["core_fp"],
                prev_section_fps=parts2["section_fps"],
            )
            self.assertIn("## MIND.md", cleared)
            self.assertIn("已清空", cleared)
        finally:
            gw.bridge.close()
            gw.store.db.close()

    def test_weekly_activity_matrix_zero_threshold_collision_free_and_strict_as_of(self) -> None:
        self._seed_context_db()
        people_dir = self.data / "memories" / "people"
        people_dir.mkdir(parents=True, exist_ok=True)
        (people_dir / "林明轩.md").write_text("# 林明轩（明宣） · 内部同事\n负责产品协作。\n", encoding="utf-8")

        tz = dt.timezone(dt.timedelta(hours=8))

        def _ts(day_s: str, hour: int = 10) -> float:
            d = dt.date.fromisoformat(day_s)
            return dt.datetime(d.year, d.month, d.day, hour, 0, 0, tzinfo=tz).timestamp()

        with closing(context_store.ContextStore(self.data / "context")) as store:
            with store.write():
                items = [
                    ("ext-1", "feishu", "feishu_message", "oc_dm_ext", "飞书私聊 · Mingxuan ZHOU 周明宣",
                     "Mingxuan ZHOU 周明宣", "飞书私聊 · Mingxuan ZHOU 周明宣",
                     "请问报价单这周能确认吗？", _ts("2026-12-02", 14),
                     json.dumps({"sender_id": "ou_ext_1", "chat_type": "p2p", "msg_type": "text", "is_self": False})),
                    ("ext-2", "feishu", "feishu_message", "oc_dm_ext", "飞书私聊 · Mingxuan ZHOU 周明宣",
                     "我（Alex Owner）", "飞书私聊 · Mingxuan ZHOU 周明宣",
                     "收到，我明天发你更新版", _ts("2026-12-03", 9),
                     json.dumps({"sender_id": "ou_owner", "chat_type": "p2p", "msg_type": "text", "is_self": True})),
                    ("int-1", "feishu", "feishu_message", "oc_dm_int", "飞书私聊 · 林明轩",
                     "用户9988", "飞书私聊 · 林明轩",
                     "早上先看下需求列表", _ts("2026-12-01", 11),
                     json.dumps({"sender_id": "ou_int_1", "chat_type": "p2p", "msg_type": "text", "is_self": False})),
                    ("int-2", "feishu", "feishu_message", "oc_dm_int", "飞书私聊 · 林明轩",
                     "林明轩", "飞书私聊 · 林明轩",
                     "评审文档已更新", _ts("2026-12-08", 16),
                     json.dumps({"sender_id": "ou_int_1", "chat_type": "p2p", "msg_type": "text", "is_self": False})),
                    ("bot-1", "feishu", "feishu_message", "oc_grp_1", "告警群",
                     "部署机器人", "飞书群·告警群",
                     "构建完成", _ts("2026-12-09", 10),
                     json.dumps({"sender_id": "cli_bot_1", "chat_type": "group", "msg_type": "interactive", "is_self": False})),
                    ("future-1", "feishu", "feishu_message", "oc_dm_future", "飞书私聊 · 未来访客",
                     "未来访客", "飞书私聊 · 未来访客",
                     "这条消息在截止日之后", _ts("2026-12-12", 10),
                     json.dumps({"sender_id": "ou_future", "chat_type": "p2p", "msg_type": "text", "is_self": False})),
                ]
                from streams.connectors import publish_connector_records

                publish_connector_records(
                    store.stream_store(),
                    [
                        {
                            "id": row[0],
                            "connector": row[1],
                            "item_type": row[2],
                            "thread_id": row[3],
                            "title": row[4],
                            "sender": row[5],
                            "channel": row[6],
                            "content": row[7],
                            "occurred_at": row[8],
                            "updated_at": _ts("2026-12-12", 12),
                            "metadata": row[9],
                        }
                        for row in items
                    ],
                )

                payload = {
                    "recorded_at": _ts("2026-12-05", 15),
                    "title": "内部同步",
                    "spans": [
                        {"id": "sp1", "recorded_at": _ts("2026-12-05", 15), "speaker": "明宣", "is_owner": False, "text": "这个版本下周二能提测"},
                        {"id": "sp_future", "recorded_at": _ts("2026-12-14", 15), "speaker": "未来录音人", "is_owner": False, "text": "未来录音不能泄露"},
                    ],
                }
                store.db.execute(
                    """INSERT INTO sources(id, owner, generation, version, revision, hash, deleted, text, payload, updated)
                       VALUES(?, 'owner', 1, 1, 'rev1', 'h1', 0, ?, ?, ?)""",
                    ("src-1", "内部同步", json.dumps(payload, ensure_ascii=False), _ts("2026-12-06", 16)),
                )
            from streams.audio import publish_audio_source
            publish_audio_source(store, store.stream_store(), "src-1")

        jdir = self.data / "memories" / "journal" / "2026-12"
        jdir.mkdir(parents=True, exist_ok=True)
        (jdir / "2026-12-09.md").write_text("# 2026-12-09 报价与提测\n讨论了报价与提测。\n", encoding="utf-8")
        (jdir / "2026-12-12.md").write_text("# 2026-12-12\n未来日志绝对不能泄露。\n", encoding="utf-8")

        report = horizon_review.build_horizon_matrix_report(
            self.data,
            as_of="2026-12-10",
            lookback_days=21,
            local_tz=tz,
        )
        by_name = {r["name"]: r for r in report["weekly_matrix"]["rows"]}

        self.assertIn("林明轩", by_name)
        self.assertIn("Mingxuan ZHOU 周明宣", by_name)
        self.assertEqual(by_name["林明轩"]["total_active_days"], 3)
        self.assertEqual(by_name["Mingxuan ZHOU 周明宣"]["total_active_days"], 2)
        self.assertIn("[我发]", by_name["Mingxuan ZHOU 周明宣"]["last_preview"])

        self.assertNotIn("部署机器人", by_name)
        self.assertNotIn("未来访客", by_name)
        self.assertNotIn("未来录音人", by_name)
        self.assertNotIn("用户9988", by_name)

        # Lightweight journal index (no prose dump) strictly <= as_of
        self.assertEqual([j["date"] for j in report["journal_index"]], ["2026-12-09"])
        self.assertNotIn("content", report["journal_index"][0])
        # Built-in prompt stays compact (< 600 chars) for DSH trigger budget
        self.assertLess(len(horizon_review.DEFAULT_HORIZON_PROMPT), 600)

    def test_scheduled_task_one_time_seed_never_resurrects_after_delete(self) -> None:
        store = scheduled_tasks.ScheduledTaskStore(self.data)
        seeded = store.ensure_default_horizon_task()
        self.assertIsNotNone(seeded)
        assert seeded is not None
        self.assertEqual(seeded["id"], horizon_review.DEFAULT_HORIZON_TASK_ID)
        self.assertEqual(seeded["schedule_kind"], "weekly")
        self.assertEqual(seeded["weekdays"], [6])
        self.assertEqual(seeded["time"], "21:00")

        # Calling again is a no-op
        self.assertIsNone(store.ensure_default_horizon_task())

        # Deleting the task must NEVER be resurrected on future startups
        store.delete_task(horizon_review.DEFAULT_HORIZON_TASK_ID)
        self.assertEqual(store.list_tasks(), [])
        self.assertIsNone(store.ensure_default_horizon_task())
        self.assertEqual(store.list_tasks(), [])

    async def test_dsh_scheduled_silent_drop_uses_dict_threads_and_blocks_outbound(self) -> None:
        gw = self._make_gateway(agy=False)
        try:
            task = gw.scheduled_tasks.ensure_default_horizon_task()
            assert task is not None
            task_id = task["id"]
            _, slot_key, work_id = gw.scheduled_tasks.claim_manual_run(task_id)
            gw._dispatch_scheduled_task(task, slot_key=slot_key, work_id=work_id, trigger_kind="manual")

            trig = gw.bridge.db.execute("SELECT kind, thread_id, text FROM triggers").fetchone()
            self.assertEqual(trig["kind"], "scheduled_task")
            self.assertLess(len(trig["text"]), 1200)

            # Real DSH ticket payload uses dict list for `threads`: [{"key": "momo:scheduled:..."}]
            ended_ticket = {
                "id": "t-sched-1",
                "state": "ended",
                "strength": "explicit",
                "threads": [{"key": f"momo:scheduled:{task_id}:{slot_key}", "source": "momo"}],
                "ended": {"outcome": "dropped", "summary": "[dropped] 核实无高杠杆异常，静默结案"},
            }
            gw._sync_scheduled_ticket_outcomes([ended_ticket])
            settled = gw.scheduled_tasks.get_task(task_id)
            assert settled is not None
            self.assertEqual(settled["last_run_status"], "skipped")
            self.assertIn("静默结案", settled["last_run_summary"])

            # Subsequent poll with the SAME old ticket must NOT clobber a newer run's status!
            gw.scheduled_tasks.record_outcome(task_id, status="completed", summary="新一次推送成功")
            gw._sync_scheduled_ticket_outcomes([ended_ticket])
            after_repoll = gw.scheduled_tasks.get_task(task_id)
            assert after_repoll is not None
            self.assertEqual(after_repoll["last_run_status"], "completed")

            # _deliver_outbound MUST block (410 gone) any chatty outbound on a `dropped` scheduled ticket!
            gw._cached_tickets = [ended_ticket]
            resp = gw._deliver_outbound({
                "id": "dsh-chatty-dropped-1",
                "kind": "reply",
                "text": "本周巡检无异常",
                "ticket_id": "t-sched-1",
                "channel": {"id": f"scheduled:{task_id}:{slot_key}"},
            })
            self.assertEqual(resp.status, 410)
            self.assertEqual(gw.store.db.execute("SELECT COUNT(*) FROM messages WHERE role='assistant'").fetchone()[0], 0)
        finally:
            gw.bridge.close()
            gw.store.db.close()

    async def test_agy_scheduled_horizon_silent_empty_and_notify_outcomes(self) -> None:
        gw = self._make_gateway(agy=True)
        try:
            task = gw.scheduled_tasks.ensure_default_horizon_task()
            assert task is not None
            task_id = task["id"]

            # 1. Silent dropped worker -> 0 chat messages, status='skipped'
            t1, s1, w1 = gw.scheduled_tasks.claim_manual_run(task_id)
            dropped_res = WorkerResult(ticket_id=w1, status="dropped", summary="[dropped] 无需打扰", reply_text="", worktree_path=str(self.data))
            with patch("backends.agy.gateway.AgyWorkerRunner.run_task", return_value=dropped_res):
                gw._dispatch_scheduled_task(t1, slot_key=s1, work_id=w1, trigger_kind="manual")
                await asyncio.gather(*list(gw._worker_tasks))
            self.assertEqual(gw.scheduled_tasks.get_task(task_id)["last_run_status"], "skipped")
            self.assertEqual(gw.store.db.execute("SELECT COUNT(*) FROM messages WHERE role='assistant'").fetchone()[0], 0)

            # 2. Empty-reply completed worker -> treated as skipped, 0 chat messages
            t2, s2, w2 = gw.scheduled_tasks.claim_manual_run(task_id)
            empty_res = WorkerResult(ticket_id=w2, status="completed", summary="无内容", reply_text="   ", worktree_path=str(self.data))
            with patch("backends.agy.gateway.AgyWorkerRunner.run_task", return_value=empty_res):
                gw._dispatch_scheduled_task(t2, slot_key=s2, work_id=w2, trigger_kind="manual")
                await asyncio.gather(*list(gw._worker_tasks))
            self.assertEqual(gw.scheduled_tasks.get_task(task_id)["last_run_status"], "skipped")
            self.assertEqual(gw.store.db.execute("SELECT COUNT(*) FROM messages WHERE role='assistant'").fetchone()[0], 0)

            # 3. Verified finding -> delivers 1 chat message, status='completed'
            t3, s3, w3 = gw.scheduled_tasks.claim_manual_run(task_id)
            notify_res = WorkerResult(
                ticket_id=w3,
                status="completed",
                summary="提醒合同细节 9 天未回",
                reply_text="查过飞书和录音后有一处值得提醒你：12 月 1 号发出去的合同细节已经安静九天了，要不要顺手轻问一句？",
                worktree_path=str(self.data),
            )
            with patch("backends.agy.gateway.AgyWorkerRunner.run_task", return_value=notify_res):
                gw._dispatch_scheduled_task(t3, slot_key=s3, work_id=w3, trigger_kind="manual")
                await asyncio.gather(*list(gw._worker_tasks))
            self.assertEqual(gw.scheduled_tasks.get_task(task_id)["last_run_status"], "completed")
            rows = gw.store.db.execute("SELECT content FROM messages WHERE role='assistant'").fetchall()
            self.assertEqual(len(rows), 1)
            self.assertIn("合同细节", rows[0]["content"])
        finally:
            gw.bridge.close()
            gw.store.db.close()

    def test_cli_horizon_review_matrix(self) -> None:
        (self.data / "memories" / "MIND.md").write_text("# 心智快照\n- 等回信（2026-12-05）\n", encoding="utf-8")
        parser = momo_cli._build_parser()
        args = parser.parse_args(["--data-dir", str(self.data), "horizon-review", "--matrix", "--as-of", "2026-12-10", "--lookback-days", "21"])
        out = momo_cli._cmd_horizon_review(self.data, args)
        self.assertTrue(out["ok"])
        self.assertEqual(out["as_of"], "2026-12-10")
        self.assertTrue(out["has_mind_md"])
        self.assertIn("weekly_matrix", out)
        self.assertIn("journal_index", out)


if __name__ == "__main__":
    unittest.main()

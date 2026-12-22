"""Unit tests for MIND.md Theory-of-Mind hot injection and Agent-backed Horizon Review."""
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
            return AgyGateway(
                self.data,
                self._make_connection(),
                python_executable=Path(sys.executable),
                base_env=dict(os.environ),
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

    def test_mind_md_notebook_resolution_graph_exclusion_and_recall_dedup(self) -> None:
        mem = momo_memory.MoMoMemory(self.data)
        for kwargs in (
            {"category": "note", "path": "MIND.md"},
            {"category": "note", "path": "mind"},
            {"category": "mind"},
            {"category": "note", "slug": "MIND"},
        ):
            kind, slug, rel, full = mem.resolve_notebook_target(**kwargs)
            self.assertEqual(kind, "note")
            self.assertEqual(slug, "MIND")
            self.assertEqual(rel, "MIND.md")
            self.assertEqual(full, self.data / "memories" / "MIND.md")

        mind_body = "# 第一人称心智快照\n\n- 正在等测试客户确认报价方案（2026-12-01）[[projects/alpha.md]]\n"
        (self.data / "memories" / "MIND.md").write_text(mind_body, encoding="utf-8")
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

    def test_mind_md_hot_injected_without_artificial_truncation_in_pulse_and_agy(self) -> None:
        long_tail = "TAIL_MARKER_BEYOND_2000_CHARS"
        long_mind = (
            "# 心智快照\n\n"
            + ("- 等待某关键合作方回传最终排期确认（2026-12-03）[[projects/beta.md]]\n" * 60)
            + f"- {long_tail}\n"
        )
        self.assertGreater(len(long_mind), 2000)
        (self.data / "memories" / "MIND.md").write_text(long_mind, encoding="utf-8")

        # 1. Life Pulse brief injects full MIND.md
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
        self.assertIn(long_tail, brief)

        # 2. AGY gateway hot-injects full MIND.md, excludes from Top-40 vault index, and refreshes on change/deletion
        gw = self._make_gateway(agy=True)
        try:
            parts1 = gw._read_memory_snapshot_parts()
            self.assertIn("MIND.md", parts1["core_sections"])
            self.assertIn(long_tail, parts1["core_sections"]["MIND.md"])
            self.assertNotIn("- `MIND.md` —", parts1["index_section"])

            updated_mind = "# 心智快照\n\n- 刚新增：等设计团队给首页终稿（2026-12-10）\n"
            (self.data / "memories" / "MIND.md").write_text(updated_mind, encoding="utf-8")
            parts2 = gw._read_memory_snapshot_parts()
            refresh = gw._build_resumed_memory_refresh(
                parts2,
                prev_fp=parts1["core_fp"],
                prev_section_fps=parts1["section_fps"],
            )
            self.assertIn("## MIND.md", refresh)
            self.assertIn("等设计团队给首页终稿", refresh)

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
        (people_dir / "林明轩.md").write_text("# 林明轩 · 内部同事（明宣）\n负责产品协作。\n", encoding="utf-8")

        tz = dt.timezone(dt.timedelta(hours=8))

        def _ts(day_s: str, hour: int = 10) -> float:
            d = dt.date.fromisoformat(day_s)
            return dt.datetime(d.year, d.month, d.day, hour, 0, 0, tzinfo=tz).timestamp()

        with closing(context_store.ContextStore(self.data / "context")) as store:
            with store.write():
                items = [
                    # External customer "Mingxuan ZHOU 周明宣" — zero threshold must keep!
                    # Must NOT collide with internal colleague 林明轩 (alias 明宣).
                    ("ext-1", "feishu", "feishu_message", "oc_dm_ext", "飞书私聊 · Mingxuan ZHOU 周明宣",
                     "Mingxuan ZHOU 周明宣", "飞书私聊 · Mingxuan ZHOU 周明宣",
                     "请问报价单这周能确认吗？", _ts("2026-12-02", 14),
                     json.dumps({"sender_id": "ou_ext_1", "chat_type": "p2p", "msg_type": "text", "is_self": False})),
                    ("ext-2", "feishu", "feishu_message", "oc_dm_ext", "飞书私聊 · Mingxuan ZHOU 周明宣",
                     "我（Alex Owner）", "飞书私聊 · Mingxuan ZHOU 周明宣",
                     "收到，我明天发你更新版", _ts("2026-12-03", 9),
                     json.dumps({"sender_id": "ou_owner", "chat_type": "p2p", "msg_type": "text", "is_self": True})),
                    # Internal colleague 林明轩 (1st msg anonymous under same sender_id, 2nd msg named)
                    ("int-1", "feishu", "feishu_message", "oc_dm_int", "飞书私聊 · 林明轩",
                     "用户9988", "飞书私聊 · 林明轩",
                     "早上先看下需求列表", _ts("2026-12-01", 11),
                     json.dumps({"sender_id": "ou_int_1", "chat_type": "p2p", "msg_type": "text", "is_self": False})),
                    ("int-2", "feishu", "feishu_message", "oc_dm_int", "飞书私聊 · 林明轩",
                     "林明轩", "飞书私聊 · 林明轩",
                     "评审文档已更新", _ts("2026-12-08", 16),
                     json.dumps({"sender_id": "ou_int_1", "chat_type": "p2p", "msg_type": "text", "is_self": False})),
                    # Bot message must be excluded
                    ("bot-1", "feishu", "feishu_message", "oc_grp_1", "告警群",
                     "部署机器人", "飞书群·告警群",
                     "构建完成", _ts("2026-12-09", 10),
                     json.dumps({"sender_id": "cli_bot_1", "chat_type": "group", "msg_type": "interactive", "is_self": False})),
                    # Future message after as_of=2026-12-10 must NEVER leak
                    ("future-1", "feishu", "feishu_message", "oc_dm_future", "飞书私聊 · 未来访客",
                     "未来访客", "飞书私聊 · 未来访客",
                     "这条消息在截止日之后", _ts("2026-12-12", 10),
                     json.dumps({"sender_id": "ou_future", "chat_type": "p2p", "msg_type": "text", "is_self": False})),
                ]
                for row in items:
                    store.db.execute(
                        """INSERT INTO connector_items
                           (id, connector, item_type, thread_id, title, sender, channel, content, occurred_at, updated_at, metadata)
                           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
                        (row[0], row[1], row[2], row[3], row[4], row[5], row[6], row[7], row[8], _ts("2026-12-12", 12), row[9]),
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
                    ("src-1", "内部同步", json.dumps(payload, ensure_ascii=False), _ts("2026-12-14", 16)),
                )

        jdir = self.data / "memories" / "journal" / "2026-12"
        jdir.mkdir(parents=True, exist_ok=True)
        (jdir / "2026-12-09.md").write_text("# 2026-12-09\n讨论了报价与提测。\n", encoding="utf-8")
        (jdir / "2026-12-12.md").write_text("# 2026-12-12\n未来日志绝对不能泄露。\n", encoding="utf-8")

        evidence = horizon_review.build_horizon_evidence(
            self.data,
            as_of="2026-12-10",
            lookback_days=21,
            local_tz=tz,
        )
        matrix = evidence["weekly_matrix"]
        by_name = {r["name"]: r for r in matrix["rows"]}

        self.assertIn("林明轩", by_name)
        self.assertIn("Mingxuan ZHOU 周明宣", by_name)
        self.assertEqual(by_name["林明轩"]["total_active_days"], 3)
        self.assertEqual(by_name["Mingxuan ZHOU 周明宣"]["total_active_days"], 2)
        self.assertIn("[我发]", by_name["Mingxuan ZHOU 周明宣"]["last_preview"])

        self.assertNotIn("部署机器人", by_name)
        self.assertNotIn("未来访客", by_name)
        self.assertNotIn("未来录音人", by_name)
        self.assertNotIn("用户9988", by_name)
        self.assertEqual([j["date"] for j in evidence["journals"]], ["2026-12-09"])

        # Prompt carries full verification instructions + silent-drop contract
        prompt = horizon_review.build_horizon_agent_prompt(evidence, trigger_kind="scheduled")
        self.assertIn("search_memory", prompt)
        self.assertIn("[dropped]", prompt)
        self.assertIn("Mingxuan ZHOU 周明宣", prompt)

    def test_config_due_window_and_outcome_ledger(self) -> None:
        cfg = horizon_review.write_horizon_config(
            self.data,
            {"enabled": True, "weekday": 6, "hour": 21, "minute": 0, "lookback_days": 30},
        )
        self.assertEqual(cfg["lookback_days"], 30)

        tz = dt.timezone(dt.timedelta(hours=8))
        before = dt.datetime(2026, 12, 13, 20, 55, tzinfo=tz)
        self.assertIsNone(horizon_review.due_horizon_window(self.data, now_dt=before))
        after = dt.datetime(2026, 12, 13, 21, 5, tzinfo=tz)
        self.assertEqual(horizon_review.due_horizon_window(self.data, now_dt=after), ("2026-W50", "2026-12-13"))

        horizon_review.write_horizon_config(self.data, {"enabled": False})
        self.assertIsNone(horizon_review.due_horizon_window(self.data, now_dt=after))

        # Outcome transitions: dispatched -> notify cannot be downgraded back to silent
        horizon_review.archive_horizon_run(self.data, edition_id="2026-W50", as_of="2026-12-13", lookback_days=30)
        horizon_review.record_horizon_outcome(
            self.data,
            edition_id="2026-W50",
            status="notify",
            delivered=True,
            message_id="msg-1",
            summary="提醒外部报价已静默 9 天",
        )
        after_silent = horizon_review.record_horizon_outcome(
            self.data,
            edition_id="2026-W50",
            status="silent",
            delivered=False,
        )
        self.assertEqual(after_silent["status"], "notify")
        self.assertTrue(after_silent["delivered"])

    async def test_superagent_gateway_dispatches_real_agent_and_tracks_silent_drop(self) -> None:
        (self.data / "memories" / "MIND.md").write_text(
            "# 心智快照\n\n- 等外部伙伴回复合同细节（2026-12-01）\n",
            encoding="utf-8",
        )
        gw = self._make_gateway(agy=False)
        try:
            # Respects _background_hold()
            with patch.object(gw, "_background_hold", return_value=True):
                self.assertIsNone(await gw._maybe_schedule_horizon_review())

            # Scheduled dispatch enqueues a real `life_signals` Agent trigger on `horizon:2026-W50`
            with patch.object(horizon_review, "due_horizon_window", return_value=("2026-W50", "2026-12-13")):
                dispatched = await gw._maybe_schedule_horizon_review()
                assert dispatched is not None
                self.assertTrue(dispatched["ok"])
                self.assertEqual(dispatched["status"], "started")
                self.assertEqual(dispatched["edition_id"], "2026-W50")

                # Second call for same edition skips idempotently
                self.assertIsNone(await gw._maybe_schedule_horizon_review())

            trig = gw.bridge.db.execute("SELECT kind, thread_id, addressed, text FROM triggers").fetchone()
            self.assertIsNotNone(trig)
            self.assertEqual(trig["kind"], "life_signals")
            self.assertEqual(trig["thread_id"], "horizon:2026-W50")
            self.assertEqual(trig["addressed"], 1)
            self.assertIn("等外部伙伴回复合同细节", trig["text"])

            # When DSH worker exits silently (`outcome='dropped'`), ledger flips to `silent` with 0 chat messages
            gw._sync_horizon_ticket_outcomes([
                {
                    "id": "t-h1",
                    "state": "ended",
                    "threads": ["momo:horizon:2026-W50"],
                    "ended": {"outcome": "dropped", "summary": "[deposited] 核实合同已在线下收尾，无需打扰"},
                }
            ])
            runs = horizon_review.list_archived_runs(self.data)
            self.assertEqual(runs[0]["status"], "silent")
            self.assertFalse(runs[0]["delivered"])
            self.assertIn("无需打扰", runs[0]["summary"])
            msg_count = gw.store.db.execute("SELECT COUNT(*) FROM messages WHERE role='assistant'").fetchone()[0]
            self.assertEqual(msg_count, 0)
        finally:
            gw.bridge.close()
            gw.store.db.close()

    async def test_agy_gateway_dispatches_real_worker_silent_and_notify(self) -> None:
        (self.data / "memories" / "MIND.md").write_text(
            "# 心智快照\n\n- 等外部伙伴回复合同细节（2026-12-01）\n",
            encoding="utf-8",
        )
        gw = self._make_gateway(agy=True)
        try:
            evidence_silent = horizon_review.build_horizon_evidence(self.data, as_of="2026-12-10", lookback_days=21)
            # 1. Silent worker run (`status='dropped'`, empty reply_text -> zero chat messages!)
            silent_result = WorkerResult(
                ticket_id="horizon-2026-W50",
                status="dropped",
                summary="[dropped] 核实所有跟进线均正常，无需打扰",
                reply_text="",
                worktree_path=str(self.data),
            )
            with patch("backends.agy.gateway.AgyWorkerRunner.run_task", return_value=silent_result):
                gw._dispatch_horizon_review(
                    edition_id="2026-W50",
                    as_of="2026-12-10",
                    evidence=evidence_silent,
                    trigger_kind="scheduled",
                )
                if gw._worker_tasks:
                    await asyncio.gather(*list(gw._worker_tasks))

            runs = {r["edition_id"]: r for r in horizon_review.list_archived_runs(self.data)}
            self.assertEqual(runs["2026-W50"]["status"], "silent")
            self.assertFalse(runs["2026-W50"]["delivered"])
            self.assertEqual(gw.store.db.execute("SELECT COUNT(*) FROM messages WHERE role='assistant'").fetchone()[0], 0)

            # 2. Notify worker run (`status='completed'` -> delivers 1 message + marks notify)
            evidence_notify = horizon_review.build_horizon_evidence(self.data, as_of="2026-12-17", lookback_days=21)
            notify_result = WorkerResult(
                ticket_id="horizon-2026-W51",
                status="completed",
                summary="提醒合同细节 9 天未回复",
                reply_text="翻了这几周的脉络，查过飞书和录音后有一处值得提醒你：12 月 1 号发出去的合同细节已经安静九天，要不要顺手轻问一句？",
                worktree_path=str(self.data),
            )
            with patch("backends.agy.gateway.AgyWorkerRunner.run_task", return_value=notify_result):
                gw._dispatch_horizon_review(
                    edition_id="2026-W51",
                    as_of="2026-12-17",
                    evidence=evidence_notify,
                    trigger_kind="manual",
                )
                if gw._worker_tasks:
                    await asyncio.gather(*list(gw._worker_tasks))

            runs = {r["edition_id"]: r for r in horizon_review.list_archived_runs(self.data)}
            self.assertEqual(runs["2026-W51"]["status"], "notify")
            self.assertTrue(runs["2026-W51"]["delivered"])
            rows = gw.store.db.execute("SELECT content FROM messages WHERE role='assistant'").fetchall()
            self.assertEqual(len(rows), 1)
            self.assertIn("合同细节", rows[0]["content"])
        finally:
            gw.bridge.close()
            gw.store.db.close()

    def test_cli_horizon_review_matrix_and_config(self) -> None:
        (self.data / "memories" / "MIND.md").write_text("# 心智快照\n- 等回信（2026-12-05）\n", encoding="utf-8")
        parser = momo_cli._build_parser()

        args_cfg = parser.parse_args(["--data-dir", str(self.data), "horizon-review", "--weekday", "5", "--hour", "20", "--lookback-days", "35"])
        out_cfg = momo_cli._cmd_horizon_review(self.data, args_cfg)
        self.assertTrue(out_cfg["ok"])
        self.assertTrue(out_cfg["updated"])
        self.assertEqual(out_cfg["config"]["weekday"], 5)
        self.assertEqual(out_cfg["config"]["lookback_days"], 35)

        args_mat = parser.parse_args(["--data-dir", str(self.data), "horizon-review", "--matrix", "--as-of", "2026-12-10", "--lookback-days", "21"])
        out_mat = momo_cli._cmd_horizon_review(self.data, args_mat)
        self.assertTrue(out_mat["ok"])
        self.assertEqual(out_mat["as_of"], "2026-12-10")
        self.assertTrue(out_mat["summary"]["has_mind_md"])
        self.assertIn("weekly_matrix", out_mat)


if __name__ == "__main__":
    unittest.main()

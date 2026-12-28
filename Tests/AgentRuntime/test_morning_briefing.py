"""Tests for 4-dimensional holistic Morning Briefing synthesis, pre-dawn refresh, and multi-batch Dream context."""
from __future__ import annotations

from datetime import datetime
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import AsyncMock, Mock, patch
import uuid

from aiohttp.test_utils import TestClient, TestServer

ROOT = Path(__file__).resolve().parents[2]
for extra in (
    ROOT / "Apps/MacApp/Runtime",
    ROOT / "Apps/MacApp/Context",
    ROOT / "Apps/MacApp/Access",
):
    if str(extra) not in sys.path:
        sys.path.insert(0, str(extra))

import momo_agent
from context_store import ContextStore, digest
from conversation_store import ProductStore
import daily_review
from device_telemetry import sync_device_telemetry
from health_store import sync_health
import morning_briefing
from phone_sources import sync_phone_source
from rtc_transport import permitted_route
from superagent_gateway import SuperAgentGateway


class HolisticMorningBriefingTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.data = Path(self.tmp.name) / "Agent"
        self.conn = momo_agent.initialize(self.data, 19865)
        self.now_dt = datetime(2026, 11, 17, 8, 5, 0)
        self.now_ts = self.now_dt.timestamp()

    def _seed_rich_context(self) -> None:
        dev = str(uuid.uuid4())
        lib = str(uuid.uuid4())
        store = ContextStore(self.data / "context")
        try:
            # 1. Recent recording with owner + colleague turns
            spans = [
                {"id": str(uuid.uuid4()), "text": "[我] 概念测试灰度白名单今天上午要定下来", "recorded_at": self.now_ts - 14 * 3600},
                {"id": str(uuid.uuid4()), "text": "[继超] 好，P0 客户问题我们按 4 小时内响应执行", "recorded_at": self.now_ts - 14 * 3600 + 25},
            ]
            joined = "\n".join(s["text"] for s in spans)
            store.sync_source({
                "library_id": lib,
                "session_id": str(uuid.uuid4()),
                "device_id": dev,
                "generation": 1,
                "version": 1,
                "deleted": False,
                "recorded_at": self.now_ts - 14 * 3600,
                "title": "灰度与分级响应对齐",
                "text_sha256": digest(joined),
                "spans": spans,
            })

            # 2. HealthSnapshot v2 with overnight sleep + 7d HRV/RHR baselines
            win_start = self.now_ts - 7 * 86400
            sync_health(store, {
                "device_id": dev,
                "revision": 1,
                "state": "enabled",
                "observed_at": self.now_ts - 120,
                "window_start": win_start,
                "window_end": self.now_ts - 120,
                "timezone": "Asia/Shanghai",
                "observations": [
                    {
                        "metric": "hrv_sdnn",
                        "unit": "ms",
                        "value": 45.0,
                        "start": self.now_ts - 2 * 86400,
                        "end": self.now_ts - 86400,
                        "source_name": "Apple Health · 每日均值",
                        "source_bundle": "com.apple.Health.daily_avg",
                    },
                    {
                        "metric": "hrv_sdnn",
                        "unit": "ms",
                        "value": 55.0,
                        "start": self.now_ts - 600,
                        "end": self.now_ts - 300,
                        "source_name": "Apple Watch",
                        "source_bundle": "com.apple.health.watch",
                    },
                    {
                        "metric": "resting_heart_rate",
                        "unit": "count/min",
                        "value": 56.0,
                        "start": self.now_ts - 86400,
                        "end": self.now_ts - 200,
                        "source_name": "Apple Health · 每日均值",
                        "source_bundle": "com.apple.Health.daily_avg",
                    },
                    {
                        "metric": "steps",
                        "unit": "count",
                        "value": 6840.0,
                        "start": self.now_ts - 86400,
                        "end": self.now_ts - 200,
                        "source_name": "Apple Health · 每日合计",
                        "source_bundle": "com.apple.Health",
                    },
                ],
                "sleep_sessions": [
                    {
                        "id": "sleep-last-night",
                        "start": self.now_ts - 7.5 * 3600,
                        "end": self.now_ts - 0.8 * 3600,
                        "asleep_seconds": 6.8 * 3600,
                        "in_bed_seconds": 7.2 * 3600,
                        "deep_seconds": 1.1 * 3600,
                        "core_seconds": 4.1 * 3600,
                        "rem_seconds": 1.6 * 3600,
                        "awake_seconds": 0.4 * 3600,
                        "source_name": "Apple Watch",
                        "source_bundle": "com.apple.health.watch",
                    }
                ],
                "workouts": [],
                "activity_summaries": [],
            })

            # 3. Calendar + Reminders + Device Telemetry
            sync_phone_source(store, {
                "device_id": dev,
                "kind": "reminders",
                "revision": 1,
                "state": "enabled",
                "observed_at": self.now_ts - 60,
                "window_start": self.now_ts - 86400,
                "window_end": self.now_ts - 60,
                "timezone": "Asia/Shanghai",
                "records": [
                    {
                        "id": "rem-investor",
                        "title": "定稿投资人 Coffee Chat 提纲",
                        "source_name": "待办事项",
                        "start": self.now_ts + 4 * 3600,
                        "all_day": False,
                    }
                ],
            })
            sync_device_telemetry(store, {
                "device_id": dev,
                "revision": 1,
                "state": "enabled",
                "observed_at": self.now_ts - 30,
                "timezone": "Asia/Shanghai",
                "phone": {
                    "battery_level": 0.92,
                    "battery_state": "unplugged",
                    "low_power_mode": False,
                    "thermal_state": 0,
                    "free_storage_bytes": 50_000_000_000,
                    "audio_route": None,
                },
                "watch": None,
            })
        finally:
            store.close()

        vault = self.data / "memories"
        (vault / "journal/2026-11").mkdir(parents=True, exist_ok=True)
        (vault / "journal/2026-11/2026-11-16.md").write_text(
            "# 2026-11-16 · 灰度白名单与分级响应\n\n- 讨论了概念测试解耦与 P0 4 小时响应。",
            encoding="utf-8",
        )

    async def test_pre_dawn_briefing_regenerates_at_morning_gate_with_all_four_dimensions(self) -> None:
        self._seed_rich_context()
        briefing_file = self.data / "memories/BRIEFING.md"
        briefing_file.write_text("# 晨间简报 · 2026-11-17\n\n半夜一点半尚未睡觉时的旧简报。", encoding="utf-8")
        pre_dawn_ts = datetime(2026, 11, 17, 1, 31, 0).timestamp()
        os.utime(briefing_file, (pre_dawn_ts, pre_dawn_ts))

        gateway = SuperAgentGateway.__new__(SuperAgentGateway)
        gateway.data = self.data
        gateway.store = ProductStore(self.data / "runtime/conversation.sqlite", {"assistant_id": "test"})
        self.addCleanup(gateway.store.db.close)
        gateway.push = Mock()
        gateway.push.briefing_alerts_enabled.return_value = False
        gateway._call_configured_llm_oneshot = Mock(
            return_value=(
                "# 晨间简报 · 2026-11-17\n\n"
                "## 状态与节律\n"
                "昨晚睡满 6.8 小时（深睡 1.1h），今早 HRV 升至 55 ms（高于均值），精力充沛适合上午推进关键决策。\n\n"
                "## 昨日原音与推进脉络\n"
                "- **灰度与分级响应**：已对齐 P0 4 小时响应机制与概念测试白名单 · `journal/2026-11/2026-11-16.md`\n\n"
                "## 今日焦点与必办\n"
                "- **定稿投资人提纲**：中午前收口明日 Coffee Chat 三分钟核心案例。\n\n"
                "## 卡片：梳理提纲\n"
                "- 纹样：记忆回环\n"
                "- 语境：投资人会面\n\n"
                "帮我把投资人会面提纲压成一页重点。"
            )
        )

        with patch("superagent_gateway.datetime", wraps=datetime) as mock_dt, patch("morning_briefing.time.time", return_value=self.now_ts):
            mock_dt.now.return_value = self.now_dt
            delivered = await gateway._deliver_morning_briefing()

        self.assertIsNotNone(delivered)
        gateway._call_configured_llm_oneshot.assert_called_once()
        prompt_sent = gateway._call_configured_llm_oneshot.call_args.args[0]
        call_kwargs = gateway._call_configured_llm_oneshot.call_args.kwargs
        self.assertEqual(call_kwargs.get("reasoning_effort"), "high")
        self.assertGreaterEqual(float(call_kwargs.get("timeout", 0.0)), 180.0)
        self.assertIn("概念测试灰度白名单", prompt_sent)
        self.assertIn("P0 客户问题我们按 4 小时内响应", prompt_sent)
        self.assertIn("定稿投资人 Coffee Chat 提纲", prompt_sent)
        # Briefing prompt omits physiology to prevent closed-world health lecturing,
        # while build_holistic_briefing_pack preserves physiology_and_recovery for Dream/callers.
        self.assertNotIn("asleep_hours", prompt_sent)
        self.assertNotIn("hrv_sdnn", prompt_sent)

        # BRIEFING.md updated with full markdown (including card), while chat message strips the raw card block
        saved_briefing = briefing_file.read_text(encoding="utf-8")
        self.assertIn("昨晚睡满 6.8 小时", saved_briefing)
        self.assertIn("## 卡片：梳理提纲", saved_briefing)
        self.assertNotIn("## 卡片：", delivered["chat_content"])
        self.assertIn("[📔 journal/2026-11/2026-11-16.md]", delivered["chat_content"])

    async def test_regenerate_endpoint_and_webrtc_allowlist(self) -> None:
        self.assertEqual(
            permitted_route("POST", "/momo/v1/briefing/regenerate"),
            ("/momo/v1/briefing/regenerate", False, False),
        )
        self._seed_rich_context()
        api_key = (self.data / "api-key").read_text(encoding="utf-8").strip()
        gateway = SuperAgentGateway(
            self.data,
            self.conn,
            python_executable=Path(sys.executable),
            base_env={},
            manage_dsh=False,
        )
        gateway._call_configured_llm_oneshot = Mock(
            return_value="## 状态与节律\n状态平稳。\n\n## 今日焦点与必办\n- **收口白名单**：上午拍板。"
        )
        # Regenerate also kicks off interest reading / todos in worker threads that fetch the
        # network and keep writing under the data dir after cleanup cancels their tasks, which
        # races TemporaryDirectory cleanup. This test covers only the briefing endpoint.
        gateway._schedule_interest_reading = Mock(return_value=None)
        gateway._schedule_today_todos = Mock(return_value=None)
        client = TestClient(TestServer(gateway.create_app()))
        with patch.object(SuperAgentGateway, "_morning_briefings", new=AsyncMock()):
            await client.start_server()
        try:
            resp = await client.post(
                "/momo/v1/briefing/regenerate",
                headers={"Authorization": f"Bearer {api_key}"},
                json={},
            )
            self.assertEqual(resp.status, 200)
            body = await resp.json()
            self.assertTrue(body["ok"])
            self.assertIn("# 晨间简报 ·", body["briefing_markdown"])
            self.assertIn("收口白名单", body["chat_content"])
        finally:
            await client.close()
            gateway.bridge.close()
            gateway.store.db.close()

    def test_multi_batch_dream_final_page_includes_final_synthesis_context(self) -> None:
        self._seed_rich_context()
        store = ContextStore(self.data / "context")
        try:
            job, created = daily_review.enqueue(store, self.data, self.now_ts, manual=True)
            self.assertTrue(created)
            with store.write():
                payload = json.loads(job["input"])
                payload["continuation_of"] = "prev-batch-id"
                store.db.execute(
                    "UPDATE memory_reviews SET first_attempt=?, input=? WHERE id=?",
                    (self.now_ts, json.dumps(payload), job["id"]),
                )
            prompt_text = daily_review.prompt(store, store.db.execute("SELECT * FROM memory_reviews WHERE id=?", (job["id"],)).fetchone())
            self.assertIn("final_synthesis_context", prompt_text)
            self.assertIn("hrv_sdnn", prompt_text)
        finally:
            store.close()

    def test_holistic_briefing_pack_and_prompt_include_awaiting_reply_connectors(self) -> None:
        import connectors

        self._seed_rich_context()
        store = ContextStore(self.data / "context")
        try:
            connectors._upsert_connector_item(
                store,
                item_id="feishu:msg:om_overnight_dm",
                connector="feishu",
                item_type="feishu_message",
                thread_id="oc_dm_zhouming",
                title="飞书私聊 (周明) · 发布口径",
                sender="周明",
                channel="飞书私聊 (周明)",
                content="[飞书私聊 (周明)] [周明] 麻烦今天确认一下客户端离线识别的发布口径。",
                occurred_at=self.now_ts - 6 * 3600,
                metadata={
                    "chat_id": "oc_dm_zhouming",
                    "chat_mode": "p2p",
                    "sender_id": "ou_zhouming",
                    "sender_name": "周明",
                    "sender_type": "user",
                    "msg_type": "text",
                    "is_self": False,
                    "policy_action": "allow",
                },
            )
        finally:
            store.close()

        chat_db = ProductStore(self.data / "runtime/conversation.sqlite", {"assistant_id": "test"})
        try:
            bundle = morning_briefing.build_holistic_briefing_pack(self.data, chat_db.db, now=self.now_ts)
        finally:
            chat_db.db.close()

        conn_updates = bundle["pack"].get("recent_connector_updates") or []
        self.assertEqual(len(conn_updates), 1)
        self.assertTrue(conn_updates[0]["awaiting_reply"])
        prompt = morning_briefing.build_morning_briefing_prompt("2026-11-17", bundle)
        self.assertIn("recent_connector_updates", prompt)
        self.assertIn("awaiting_reply", prompt)
        self.assertIn("客户端离线识别的发布口径", prompt)

    def test_briefing_prompt_enforces_cross_source_visible_pulse_contract(self) -> None:
        import connectors

        store = ContextStore(self.data / "context")
        try:
            connectors._upsert_connector_item(
                store,
                item_id="email:msg:synthetic-contract-1",
                connector="email",
                item_type="email_message",
                thread_id="thread:synthetic-contract-1",
                title="Re: 供应商保密条款第 4 条确认",
                sender="法务顾问 <counsel@example.com>",
                channel="邮件 · 法务顾问",
                content="请今天确认脱敏保留期是 30 天还是 90 天，明天终审签字。",
                occurred_at=self.now_ts - 3 * 3600,
                metadata={
                    "is_self": False,
                    "awaiting_reply": True,
                    "policy_action": "allow",
                },
            )
        finally:
            store.close()

        chat_db = ProductStore(self.data / "runtime/conversation.sqlite", {"assistant_id": "test"})
        try:
            bundle = morning_briefing.build_holistic_briefing_pack(self.data, chat_db.db, now=self.now_ts)
        finally:
            chat_db.db.close()

        self.assertTrue(bundle["has_rich_context"])
        self.assertIn("外部沟通", bundle["fallback"])

        for daytime in (False, True):
            prompt = morning_briefing.build_morning_briefing_prompt(
                "2026-11-17",
                bundle,
                daytime_update=daytime,
                local_time="15:30" if daytime else None,
            )
            self.assertIn("## 留意", prompt)
            self.assertIn("0–5 条", prompt)
            self.assertIn("不再输出 `## 状态与节律`、`## 今日焦点与必办` 或 `## 卡片：`", prompt)
            self.assertIn("只摊事实与张力，绝不替用户做决定", prompt)
            self.assertIn("只认正证据，严禁闭世界脑补", prompt)
            self.assertIn('"kill_reason"', prompt)
            self.assertNotIn("## 今日焦点与必办\n", prompt)
            self.assertNotIn("## 卡片：<", prompt)
            self.assertIn("无论来自哪一个外部渠道", prompt)
            self.assertIn("供应商保密条款第 4 条确认", prompt)
            if daytime:
                self.assertIn("2026-11-17 15:30", prompt)

    def test_cross_day_pack_includes_mind_life_todo_ledger_dedupe_chat_and_section_condensed_journals(self) -> None:
        import interest_reading

        self._seed_rich_context()
        vault = self.data / "memories"
        (vault / "MIND.md").write_text("# 心智快照\n- 等欧莱雅确认 1/8 汇报顺序。\n", encoding="utf-8")
        (vault / "life").mkdir(parents=True, exist_ok=True)
        seoul = vault / "life/seoul-trip.md"
        seoul.write_text("# 首尔跨年\n\n## 行程\n12月30日出发，1月4日返程。\n", encoding="utf-8")
        old_ts = self.now_ts - 20 * 86400
        os.utime(seoul, (old_ts, old_ts))

        # Write a >12KB multi-section journal so blind [:2600] would have clipped evening decisions.
        big_journal = vault / "journal/2026-11/2026-11-17.md"
        big_journal.write_text(
            "# 2026-11-17\n\n"
            "## 09:30 早会\n" + ("早会细节记录。" * 600) + "\n\n"
            "## 21:40 晚间关键拍板\n确认下周三客户终审不能延期，必须提前锁稿。\n",
            encoding="utf-8",
        )
        # Add 4 earlier dated journals to verify up to 5 journals sorted by date stem.
        for d in ("2026-11-16", "2026-11-15", "2026-11-14", "2026-11-13", "2026-11-12"):
            p = vault / f"journal/2026-11/{d}.md"
            p.write_text(f"# {d}\n\n## 记录\n{d} 进展。\n", encoding="utf-8")
            os.utime(p, (self.now_ts - 3600, self.now_ts - 3600))

        # Seed todos: open carried-over, completed, and recently dismissed.
        ir_store = interest_reading.InterestReadingStore(self.data)
        carried = ir_store.add_manual_todo("2026-11-14", "work", "回复书雅排期", due="明天", now=self.now_ts - 3 * 86400)
        done_item = ir_store.add_manual_todo("2026-11-17", "work", "发送周报", now=self.now_ts - 7200)
        dismissed_item = ir_store.add_manual_todo("2026-11-17", "life", "办签证材料", now=self.now_ts - 7200)
        ir_store.rollover_pending_todos("2026-11-17")
        ir_store.toggle_todo("2026-11-17", done_item["id"], True, now=self.now_ts - 3600)
        ir_store.dismiss_todo("2026-11-17", dismissed_item["id"], now=self.now_ts - 1800)

        # Seed both user & assistant recent chat turns for dedupe.
        chat_store = ProductStore(self.data / "runtime/conversation.sqlite", {"assistant_id": "test"})
        try:
            chat_store.db.execute(
                "INSERT INTO messages(id, role, content, run_id, source_key, created_at) VALUES (?,?,?,?,?,?)",
                ("m1", "user", "把给书雅的邮件发掉吧", "r1", "u:1", self.now_ts - 1200),
            )
            chat_store.db.execute(
                "INSERT INTO messages(id, role, content, run_id, source_key, created_at) VALUES (?,?,?,?,?,?)",
                ("m2", "assistant", "已发送给书雅并同步了时间。", "r1", "a:1", self.now_ts - 1100),
            )
            chat_store.db.commit()
            bundle = morning_briefing.build_holistic_briefing_pack(self.data, chat_store.db, now=self.now_ts)
        finally:
            chat_store.db.close()

        pack = bundle["pack"]
        # MIND.md and >7d life notes are now injected in pack.
        self.assertIn("等欧莱雅确认 1/8 汇报顺序", pack["mind_state"])
        self.assertEqual(len(pack["life_and_upcoming_notes"]), 1)
        self.assertIn("12月30日出发", pack["life_and_upcoming_notes"][0]["excerpt"])
        # Up to 5 journals sorted newest first, and >12KB journal preserves evening section.
        self.assertEqual(len(pack["recent_journals"]), 5)
        self.assertEqual(pack["recent_journals"][0]["note"], "journal/2026-11/2026-11-17.md")
        self.assertIn("晚间关键拍板", pack["recent_journals"][0]["excerpt"])
        self.assertIn("必须提前锁稿", pack["recent_journals"][0]["excerpt"])
        # Todo ledger & recent_chat_for_dedupe stay out of shared `pack` (avoiding circular
        # todo-fingerprint invalidation / assistant-reply cache busting) while being attached
        # on `bundle` and injected into the briefing prompt.
        self.assertNotIn("todo_ledger", pack)
        self.assertNotIn("recent_chat_for_dedupe", pack)
        ledger = bundle["todo_ledger"]
        self.assertEqual(ledger["open_todos"][0]["title"], carried["title"])
        self.assertEqual(ledger["open_todos"][0]["days_carried"], 3)
        self.assertIn("发送周报", ledger["completed_already"])
        self.assertTrue(any(d["title"] == "办签证材料" for d in ledger["recently_dismissed_5d"]))
        dedupe = bundle["recent_chat_for_dedupe"]
        self.assertEqual([t["role"] for t in dedupe], ["user", "assistant"])

        # Assistant-only reply does NOT bust generate_today_todos evidence fingerprint.
        sha_before = interest_reading._compute_today_todos_evidence_sha256(
            "2026-11-17", pack, dismissed_or_done=[], active_carried_todos=[], prior_auto_candidates=[], feedback_block=""
        )
        chat_store2 = ProductStore(self.data / "runtime/conversation.sqlite", {"assistant_id": "test"})
        try:
            chat_store2.db.execute(
                "INSERT INTO messages(id, role, content, run_id, source_key, created_at) VALUES (?,?,?,?,?,?)",
                ("m3", "assistant", "好的，没问题。", "r2", "a:2", self.now_ts - 60),
            )
            chat_store2.db.commit()
            bundle2 = morning_briefing.build_holistic_briefing_pack(self.data, chat_store2.db, now=self.now_ts)
        finally:
            chat_store2.db.close()
        sha_after = interest_reading._compute_today_todos_evidence_sha256(
            "2026-11-17", bundle2["pack"], dismissed_or_done=[], active_carried_todos=[], prior_auto_candidates=[], feedback_block=""
        )
        self.assertEqual(sha_before, sha_after)

        # Pack retains physiology for Dream/callers, while briefing prompt strips it and injects todo_ledger + dedupe.
        self.assertIsNotNone(pack["physiology_and_recovery"])
        prompt = morning_briefing.build_morning_briefing_prompt("2026-11-17", bundle)
        self.assertNotIn("physiology_and_recovery", prompt)
        self.assertIn("todo_ledger", prompt)
        self.assertIn("recent_chat_for_dedupe", prompt)
        self.assertIn("回复书雅排期", prompt)
        self.assertIn("等欧莱雅确认 1/8 汇报顺序", prompt)
        self.assertIn("12月30日出发", prompt)

    def test_condense_sections_and_todo_ledger_cross_day_edge_cases(self) -> None:
        import interest_reading

        # Single-line note > max_chars never returns empty; blockquotes are preserved.
        single = "A" * 4000
        self.assertEqual(len(morning_briefing._condense_markdown_sections(single, max_chars=3200)), 3200)
        quoted = "# 会议\n\n## 上午\n> 客户原话：必须周五前封板。\n" + ("细节。" * 1500) + "\n\n## 晚上\n晚间拍板结论。"
        condensed_q = morning_briefing._condense_markdown_sections(quoted, max_chars=1200)
        self.assertIn("必须周五前封板", condensed_q)
        self.assertIn("晚间拍板结论", condensed_q)

        # 13-section hourly journal retains both 09:00 and 21:00 sections + body.
        hourly = "# 2026-11-17\n\n" + "\n\n".join(
            f"## {h:02d}:00 会议\n第 {h} 点关键决定：" + ("记录。" * 120)
            for h in range(9, 22)
        )
        condensed_h = morning_briefing._condense_markdown_sections(hourly, max_chars=3200, per_section_chars=380)
        self.assertIn("## 21:00 会议", condensed_h)
        self.assertIn("第 21 点关键决定", condensed_h)

        # Todo ledger handles `#` in data path, post-rollover yesterday completions, and unrolled prior open todos.
        special_data = Path(self.tmp.name) / "Agent#2?test"
        special_data.mkdir(parents=True, exist_ok=True)
        ir_store = interest_reading.InterestReadingStore(special_data)
        ir_store.add_manual_todo("2026-11-15", "work", "未滚转的旧待办", now=self.now_ts - 2 * 86400)
        yest_done = ir_store.add_manual_todo("2026-11-16", "work", "昨晚刚发完合同", now=self.now_ts - 86400)
        ir_store.toggle_todo("2026-11-16", yest_done["id"], True, now=self.now_ts - 12 * 3600)
        ir_store.add_manual_todo("2026-11-17", "life", "今天买牛奶", now=self.now_ts - 3600)
        ledger = morning_briefing._read_todo_ledger(special_data, day="2026-11-17", now=self.now_ts)
        self.assertIsNotNone(ledger)
        open_titles = [it["title"] for it in ledger["open_todos"]]
        self.assertIn("未滚转的旧待办", open_titles)
        self.assertIn("今天买牛奶", open_titles)
        self.assertIn("昨晚刚发完合同", ledger["completed_already"])

    def test_normalize_two_stage_json_calm_day_and_truncated_json_safety(self) -> None:
        import memory_review

        raw_json = """```json
        {
          "candidates": [
            {"fact_a": "A", "fact_b": "B", "connection": "C", "kill_reason": null},
            {"fact_a": "X", "fact_b": "Y", "connection": "Z", "kill_reason": "已知复述"}
          ],
          "items": [
            {
              "headline": "**首尔** 与 **欧莱雅** 之间只剩 3 个工作日",
              "detail": "12 月 30 日出发，1 月 8 日要交付复盘。",
              "evidence": "> 依据：life/seoul.md × 11-16 日记"
            },
            {"headline": "第二条", "detail": "详情 2", "evidence": ""},
            {"headline": "第三条", "detail": "详情 3"},
            {"headline": "第四条", "detail": "详情 4"},
            {"headline": "第五条", "detail": "详情 5"},
            {"headline": "第六条应被截断", "detail": "详情 6"}
          ]
        }
        ```"""
        md = morning_briefing.normalize_generated_briefing("2026-11-17", raw_json)
        self.assertTrue(md.startswith("# 晨间简报 · 2026-11-17\n\n## 留意\n"))
        self.assertIn("- **首尔 与 欧莱雅 之间只剩 3 个工作日**\n  12 月 30 日出发，1 月 8 日要交付复盘。\n  > 依据：life/seoul.md × 11-16 日记", md)
        self.assertNotIn("****", md)
        self.assertNotIn("> 依据：> 依据：", md)
        self.assertNotIn("第六条应被截断", md)
        self.assertTrue(morning_briefing.has_briefing_items(md))

        # Chat formatter strips `> 依据：` / `>依据：` metadata lines while preserving headline & detail.
        chat_msg = memory_review.format_briefing_chat_message(md + "\n  >依据：额外来源")
        self.assertIn("首尔 与 欧莱雅 之间只剩 3 个工作日", chat_msg)
        self.assertNotIn("依据：", chat_msg)

        # Wrapper dict unwraps cleanly.
        wrapped = morning_briefing.normalize_generated_briefing(
            "2026-11-17",
            '{"result": {"candidates": [], "items": [{"headline": "包裹项", "detail": "补充"}]}}',
        )
        self.assertIn("- **包裹项**\n  补充", wrapped)

        # Valid calm-day JSON returns header-only and has_briefing_items == False.
        calm_md = morning_briefing.normalize_generated_briefing("2026-11-17", '{"candidates": [], "items": []}')
        self.assertEqual(calm_md, "# 晨间简报 · 2026-11-17")
        self.assertFalse(morning_briefing.has_briefing_items(calm_md))

        # Truncated/broken JSON (raw, prose-prefixed, or broken outer containing nested candidate items) never leaks.
        for bad in (
            '{"candidates": [{"fact_a": "unterminated',
            '以下是两阶段筛选结果：\n```json\n{"candidates": [{"fact_a": "unterminated',
            '{"candidates": [{"fact_a": "x", "items": [{"headline": "STOLEN"}]}], "items": [{"headline": "cut',
        ):
            self.assertEqual(morning_briefing.normalize_generated_briefing("2026-11-17", bad), "")

    async def test_calm_day_zero_item_briefing_is_idempotent_across_ticks_and_preserves_dynamic_refresh(self) -> None:
        import interest_reading

        self._seed_rich_context()
        gateway = SuperAgentGateway.__new__(SuperAgentGateway)
        gateway.data = self.data
        gateway.store = ProductStore(self.data / "runtime/conversation.sqlite", {"assistant_id": "test"})
        self.addCleanup(gateway.store.db.close)
        gateway.push = Mock()
        gateway.push.briefing_alerts_enabled.return_value = False
        gateway._notify_today_changed = Mock()
        gateway._call_configured_llm_oneshot = Mock(return_value='{"candidates": [], "items": []}')

        # First automatic morning tick at 08:05 persists calm edition once without Chat bubble.
        with patch("superagent_gateway.datetime", wraps=datetime) as mock_dt, patch("morning_briefing.time.time", return_value=self.now_ts):
            mock_dt.now.return_value = self.now_dt
            delivered = await gateway._deliver_morning_briefing(force=False, silent=False)

        self.assertIsNotNone(delivered)
        self.assertEqual(delivered["briefing_markdown"], "# 晨间简报 · 2026-11-17")
        self.assertIsNone(delivered["message_id"])
        self.assertIsNone(delivered["chat_content"])
        self.assertEqual(gateway._notify_today_changed.call_count, 1)
        ir_store = interest_reading.InterestReadingStore(self.data)
        gen_ts_1 = ir_store.get_delivered_briefing_at("2026-11-17")
        self.assertIsNotNone(gen_ts_1)

        # Second automatic 60s tick at 08:06 MUST be a pure no-op (no LLM, no notify, no generated_at clobber).
        tick2_dt = datetime(2026, 11, 17, 8, 6, 0)
        with patch("superagent_gateway.datetime", wraps=datetime) as mock_dt, patch("morning_briefing.time.time", return_value=tick2_dt.timestamp()):
            mock_dt.now.return_value = tick2_dt
            delivered2 = await gateway._deliver_morning_briefing(force=False, silent=False)

        self.assertIsNone(delivered2)
        self.assertEqual(gateway._call_configured_llm_oneshot.call_count, 1)
        self.assertEqual(gateway._notify_today_changed.call_count, 1)
        self.assertEqual(ir_store.get_delivered_briefing_at("2026-11-17"), gen_ts_1)

        # Past empty calm day (no items, no todos, no reading) is omitted from historical edition archive.
        ir_store.save_briefing_edition("2026-11-10", "# 晨间简报 · 2026-11-10", now=self.now_ts - 7 * 86400)
        editions = ir_store.list_today_editions(limit=30)
        self.assertNotIn("2026-11-10", [e["day"] for e in editions])

    async def test_non_rich_calm_day_briefing_persists_and_does_not_loop(self) -> None:
        gateway = SuperAgentGateway.__new__(SuperAgentGateway)
        gateway.data = self.data
        gateway.store = ProductStore(self.data / "runtime/conversation.sqlite", {"assistant_id": "test"})
        self.addCleanup(gateway.store.db.close)
        gateway.store.db.execute(
            "INSERT INTO messages(id, role, content, run_id, source_key, created_at) VALUES (?,?,?,?,?,?)",
            ("u1", "user", "帮我记一下明天要寄合同", "r1", "u:1", self.now_ts - 1800),
        )
        gateway.store.db.commit()
        gateway.push = Mock()
        gateway.push.briefing_alerts_enabled.return_value = False
        gateway._notify_today_changed = Mock()
        observed_stop_inside: list[bool] = []

        def _fake_oneshot(_prompt: str, **kwargs) -> str:
            stop = kwargs.get("stop")
            observed_stop_inside.append(bool(stop is not None and not stop.is_set()))
            return '{"items": []}'

        gateway._call_configured_llm_oneshot = Mock(side_effect=_fake_oneshot)

        with patch("superagent_gateway.datetime", wraps=datetime) as mock_dt, patch("morning_briefing.time.time", return_value=self.now_ts):
            mock_dt.now.return_value = self.now_dt
            first = await gateway._deliver_morning_briefing(force=False, silent=False)
            mock_dt.now.return_value = datetime(2026, 11, 17, 8, 6, 0)
            second = await gateway._deliver_morning_briefing(force=False, silent=False)

        self.assertIsNotNone(first)
        self.assertIsNone(second)
        self.assertEqual(gateway._call_configured_llm_oneshot.call_count, 1)
        self.assertEqual(observed_stop_inside, [True])
        self.assertIsNone(gateway._call_configured_llm_oneshot.call_args.kwargs.get("reasoning_effort"))
        stop_ev = gateway._call_configured_llm_oneshot.call_args.kwargs.get("stop")
        self.assertIsNotNone(stop_ev)
        self.assertTrue(stop_ev.is_set())

        # Timeout path: asyncio.wait_for timeout MUST set stop_briefing so worker thread exits cleanly.
        import asyncio
        timeout_stops: list[object] = []

        def _blocking_oneshot(_prompt: str, **kwargs) -> str:
            stop = kwargs.get("stop")
            timeout_stops.append(stop)
            if stop is not None:
                stop.wait(timeout=2.0)
            return '{"items": []}'

        gateway._call_configured_llm_oneshot = Mock(side_effect=_blocking_oneshot)
        gateway._record_provider_issue = Mock()
        orig_wait_for = asyncio.wait_for

        async def _fast_timeout(coro, timeout=None):
            return await orig_wait_for(coro, timeout=0.05)

        with (
            patch("superagent_gateway.datetime", wraps=datetime) as mock_dt,
            patch("morning_briefing.time.time", return_value=self.now_ts + 3600),
            patch("superagent_gateway.asyncio.wait_for", side_effect=_fast_timeout),
        ):
            mock_dt.now.return_value = datetime(2026, 11, 17, 9, 5, 0)
            timed_out = await gateway._deliver_morning_briefing(force=True, silent=True)

        self.assertIsNone(timed_out)
        self.assertEqual(len(timeout_stops), 1)
        self.assertTrue(timeout_stops[0].is_set())

    def test_anthropic_claude_honors_explicit_high_reasoning_effort(self) -> None:
        from anthropic_transport import build_anthropic_kwargs_for_llm

        for model in ("claude-opus-4-6", "claude-sonnet-4-6", "claude-opus-4-7"):
            kw_high = build_anthropic_kwargs_for_llm(
                {"provider": "anthropic"},
                model=model,
                messages=[{"role": "user", "content": "hi"}],
                tools=None,
                max_tokens=8192,
                reasoning_effort="high",
            )
            self.assertEqual(kw_high.get("thinking"), {"type": "adaptive"}, model)
            self.assertEqual(kw_high.get("output_config"), {"effort": "high"}, model)
            self.assertGreater(kw_high["max_tokens"], 8192, model)

            # Default oneshot (reasoning_effort=None) stays disabled as before.
            kw_default = build_anthropic_kwargs_for_llm(
                {"provider": "anthropic"},
                model=model,
                messages=[{"role": "user", "content": "hi"}],
                tools=None,
                max_tokens=4096,
                reasoning_effort=None,
            )
            self.assertEqual(kw_default.get("thinking"), {"type": "disabled"}, model)
            self.assertIsNone(kw_default.get("output_config"), model)


if __name__ == "__main__":
    unittest.main()

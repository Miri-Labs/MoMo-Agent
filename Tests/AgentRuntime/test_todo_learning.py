"""Closed-loop tests for Today Todo provenance binding, empirical calibration, and chat_feedback distillation."""
from __future__ import annotations

from contextlib import closing
import json
from pathlib import Path
import sqlite3
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Apps/MacApp/Context"))
sys.path.insert(0, str(ROOT / "Apps/MacApp/Runtime"))

import chat_feedback  # noqa: E402
from conversation_store import ProductStore, ensure_chat_feedback_schema  # noqa: E402
import interest_reading as ir  # noqa: E402
import momo_agent  # noqa: E402
import todo_learning  # noqa: E402


class _FakeOneshotRunner:
    def __init__(self, ops: list[dict]):
        self.ops = ops
        self.prompts: list[str] = []

    def complete(self, req):
        self.prompts.append(str(req.prompt))
        payload = {"operations": self.ops, "notes": "distilled"}
        return SimpleNamespace(text=json.dumps(payload, ensure_ascii=False), structured=payload)


class TodoLearningClosedLoopTests(unittest.TestCase):
    def test_prompt_wires_proactive_preferences_and_changes_evidence_fingerprint(self) -> None:
        base_pack = {
            "recent_connector_updates": [
                {
                    "connector": "feishu",
                    "type": "feishu_message",
                    "thread_id": "oc_ops",
                    "channel": "飞书群聊 (38人)",
                    "chat_mode": "group",
                    "sender": "戴佳辰",
                    "mentions_self": False,
                    "mentions_others_only": True,
                    "owner_participated": False,
                    "bot_replied_after": True,
                    "preview": "[戴佳辰] @西兰花的小号 拉人设admin",
                }
            ],
            "proactive_preferences": "# 偏好\n- 飞书群聊仅@机器人且本人未参与的工单不记为待办",
        }
        prompt = ir.build_today_todos_prompt("2026-12-23", base_pack)
        self.assertIn("proactive_preferences", prompt)
        self.assertIn("飞书群聊仅@机器人且本人未参与的工单不记为待办", prompt)
        self.assertIn('"ref": "c1"', prompt)
        self.assertIn("归属权门禁", prompt)
        self.assertIn("bot_replied_after: true", prompt)

        sha1 = ir._compute_today_todos_evidence_sha256(
            "2026-12-23",
            base_pack,
            dismissed_or_done=[],
            active_carried_todos=[],
            prior_auto_candidates=[],
            feedback_block="",
        )
        updated_pack = {**base_pack, "proactive_preferences": "# 偏好\n- 新增一条待办偏好规则"}
        sha2 = ir._compute_today_todos_evidence_sha256(
            "2026-12-23",
            updated_pack,
            dismissed_or_done=[],
            active_carried_todos=[],
            prior_auto_candidates=[],
            feedback_block="",
        )
        self.assertNotEqual(sha1, sha2, "Updating PROACTIVE_PREFERENCES.md must invalidate today_todos fingerprint")

    def test_generate_today_todos_binds_ref_to_source_meta_and_propagates_to_feedback(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, closing(sqlite3.connect(":memory:")) as chat_db:
            base = Path(tmp)
            bundle = {
                "pack": {
                    "recent_connector_updates": [
                        {
                            "connector": "feishu",
                            "type": "feishu_message",
                            "thread_id": "oc_ops_group",
                            "channel": "飞书群聊 (盛立等38人)",
                            "chat_mode": "group",
                            "sender": "万晨悦",
                            "mentions_self": False,
                            "mentions_others_only": True,
                            "owner_participated": False,
                            "bot_replied_after": True,
                            "preview": "[万晨悦] @盛立的小号 查 M 码",
                        },
                        {
                            "connector": "feishu",
                            "type": "feishu_message",
                            "thread_id": "oc_dm_shuya",
                            "channel": "飞书私聊 (刘书雅)",
                            "chat_mode": "p2p",
                            "sender": "刘书雅",
                            "awaiting_reply": True,
                            "owner_participated": True,
                            "preview": "[刘书雅] 麻烦确认人群包融合方案",
                        },
                    ],
                }
            }

            def fake_llm(prompt: str) -> str:
                self.assertIn('"ref": "c1"', prompt)
                self.assertIn('"ref": "c2"', prompt)
                return json.dumps(
                    {
                        "work": [
                            {"title": "查询 M 码状态", "detail": "万晨悦在群内 @ 请求", "source": "飞书", "ref": "c1"},
                            {"title": "回复刘书雅人群包方案", "detail": "私聊确认融合方案", "source": "飞书", "ref": "c2"},
                        ],
                        "life": [],
                    },
                    ensure_ascii=False,
                )

            with patch("morning_briefing.build_holistic_briefing_pack", return_value=bundle) as mocked_pack:
                saved = ir.generate_today_todos(base, day="2026-12-23", chat_db=chat_db, now=1_798_000_000.0, llm_fn=fake_llm)
            self.assertEqual(mocked_pack.call_args.kwargs.get("connector_purpose"), "action")
            by_title = {x["title"]: x for x in saved}

            store = ir.InterestReadingStore(base)
            store.dismiss_todo("2026-12-23", by_title["查询 M 码状态"]["id"], now=1_798_000_010.0)
            store.toggle_todo("2026-12-23", by_title["回复刘书雅人群包方案"]["id"], True, now=1_798_000_020.0)

            with closing(store._connect()) as conn:
                rows = {
                    r["title"]: dict(r)
                    for r in conn.execute("SELECT title, detail, source_meta, action FROM todo_feedback").fetchall()
                }
            m1 = json.loads(rows["查询 M 码状态"]["source_meta"])
            self.assertEqual(m1["thread_id"], "oc_ops_group")
            self.assertEqual(m1["chat_mode"], "group")
            self.assertTrue(m1["mentions_others_only"])
            self.assertTrue(m1["bot_replied_after"])
            self.assertEqual(rows["查询 M 码状态"]["detail"], "万晨悦在群内 @ 请求")

            m2 = json.loads(rows["回复刘书雅人群包方案"]["source_meta"])
            self.assertEqual(m2["thread_id"], "oc_dm_shuya")
            self.assertEqual(m2["chat_mode"], "p2p")

    def test_empirical_priors_learn_both_negative_and_positive_groups_without_hardcoding(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = ir.InterestReadingStore(Path(tmp))
            t0 = 1_798_000_000.0

            ops_meta = {
                "source_kind": "feishu_message",
                "connector": "feishu",
                "thread_id": "oc_ops_38",
                "channel": "飞书群聊 (运营38人)",
                "chat_mode": "group",
                "mentions_self": False,
                "mentions_others_only": True,
                "owner_participated": False,
            }
            core_group_meta = {
                "source_kind": "feishu_message",
                "connector": "feishu",
                "thread_id": "oc_core_3",
                "channel": "飞书群聊 (核心3人组)",
                "chat_mode": "group",
                "mentions_self": False,
                "mentions_others_only": False,
                "owner_participated": True,
            }
            dm_meta = {
                "source_kind": "feishu_message",
                "connector": "feishu",
                "thread_id": "oc_dm_1",
                "channel": "飞书私聊 (同事A)",
                "chat_mode": "p2p",
                "owner_participated": True,
            }

            items = []
            for i in range(4):
                items.append({"category": "work", "source": "飞书", "title": f"运营群工单{i}", "detail": f"群内 @ 别人请求{i}", "source_meta": ops_meta})
                items.append({"category": "work", "source": "飞书", "title": f"核心群交付{i}", "detail": f"亲自承诺推进{i}", "source_meta": core_group_meta})
                items.append({"category": "work", "source": "飞书", "title": f"私聊跟进{i}", "detail": f"一对一确认{i}", "source_meta": dm_meta})

            saved = store.save_auto_todos("2026-12-23", items, now=t0)
            ids = {x["title"]: x["id"] for x in saved}
            for i in range(4):
                store.dismiss_todo("2026-12-23", ids[f"运营群工单{i}"], now=t0 + 10 + i)
                store.toggle_todo("2026-12-23", ids[f"核心群交付{i}"], True, now=t0 + 20 + i)
                store.toggle_todo("2026-12-23", ids[f"私聊跟进{i}"], True, now=t0 + 30 + i)

            block = store.build_todo_feedback_prompt_block(21, now=t0 + 100)
            self.assertIn("切片「飞书群聊·仅@他人」：采纳/完成 0 次，删除 4 次 → 强负向先验", block)
            self.assertIn("会话「飞书群聊 (运营38人)」(thread_id=oc_ops_38)：采纳/完成 0 次，删除 4 次 → 强负向会话", block)
            # Zero hardcoding: a group where user completes tasks learns a POSITIVE prior!
            self.assertIn("切片「飞书群聊·本人参与」：采纳/完成 4 次，删除 0 次 → 正向先验", block)
            self.assertIn("会话「飞书群聊 (核心3人组)」(thread_id=oc_core_3)：采纳/完成 4 次，删除 0 次 → 正向会话", block)
            self.assertIn("切片「飞书私聊」：采纳/完成 4 次，删除 0 次 → 正向先验", block)
            self.assertIn("群内 @ 别人请求0", block)

    def test_closed_loop_cross_day_todo_dismissals_wake_consolidator_land_directly_and_feed_back(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            # Initialize real MoMo data layout + conversation.sqlite with ZERO chat_feedback_events.
            conn_cfg = momo_agent.initialize(base, 19865)
            conv_db = base / "runtime/conversation.sqlite"
            pstore = ProductStore(conv_db, conn_cfg)
            ensure_chat_feedback_schema(pstore.db, db_path=conv_db)
            pstore.db.commit()
            pstore.db.close()
            (base / "memories").mkdir(parents=True, exist_ok=True)
            (base / "memories/PROACTIVE_PREFERENCES.md").write_text("# 主动偏好\n", encoding="utf-8")

            store = ir.InterestReadingStore(base)
            day1_ts = 1_797_800_000.0  # Day 1
            day2_ts = day1_ts + 86400.0  # Day 2
            now_ts = day2_ts + 3600.0

            ops_meta = {
                "source_kind": "feishu_message",
                "connector": "feishu",
                "thread_id": "oc_ops_38",
                "channel": "飞书群聊 (运营38人)",
                "chat_mode": "group",
                "mentions_self": False,
                "mentions_others_only": True,
                "owner_participated": False,
            }

            # Day 1: 2 dismissals (single day, <3 hits) -> must NOT wake consolidator yet.
            d1_items = store.save_auto_todos(
                "2026-12-21",
                [
                    {"category": "work", "source": "飞书", "title": "群内查M码1", "detail": "@小号查M码", "source_meta": ops_meta},
                    {"category": "work", "source": "飞书", "title": "群内拉人1", "detail": "@小号设admin", "source_meta": ops_meta},
                ],
                now=day1_ts,
            )
            for it in d1_items:
                store.dismiss_todo("2026-12-21", it["id"], now=day1_ts + 60)

            consolidator = chat_feedback.FeedbackConsolidator()
            with patch("memory_review.chat_idle", return_value=True), patch(
                "provider_notice.background_provider_hold", return_value=False
            ):
                self.assertFalse(consolidator.should_run(base, now_ts=day1_ts + 120))

            # Day 2: 3rd dismissal across 2 distinct days -> MUST wake consolidator!
            d2_items = store.save_auto_todos(
                "2026-12-22",
                [
                    {"category": "work", "source": "飞书", "title": "群内产品问询", "detail": "@小号问华为智界", "source_meta": ops_meta},
                ],
                now=day2_ts,
            )
            store.dismiss_todo("2026-12-22", d2_items[0]["id"], now=day2_ts + 60)

            expected_topic = todo_learning.derive_todo_feedback_topic("work", ops_meta)
            self.assertEqual(expected_topic, "todo:work:feishu:group:mentions_others")
            bucket_key = f"reading_todo:auxiliary:negative:{expected_topic}"
            learned_rule_text = "飞书群聊中仅 @ 他人或机器人且本人未参与的请求默认不记为今日待办，仅明确 @ 本人或本人承诺时例外"

            with patch("memory_review.chat_idle", return_value=True), patch(
                "provider_notice.background_provider_hold", return_value=False
            ):
                self.assertTrue(consolidator.should_run(base, now_ts=now_ts))

                runner = _FakeOneshotRunner([
                    {
                        "op": "add_proposal",
                        "bucket_key": bucket_key,
                        "topic": expected_topic,
                        "rule_text": learned_rule_text,
                        "target_file": "PROACTIVE_PREFERENCES.md",
                        "category": "decision",
                        "source_tag": "来自今日待办反馈",
                        "evidence_quote": "多次右滑删除群内仅@他人的请求",
                    }
                ])
                res = consolidator.consolidate(base, now_ts=now_ts, oneshot_runner=runner)

                # Must land directly into PROACTIVE_PREFERENCES.md as active rule (0 pending proposals).
                self.assertEqual(res["status"], "done")
                self.assertEqual(res["rules_updated"], 1)
                self.assertEqual(res["proposals_added"], 0)
                prefs_md = (base / "memories/PROACTIVE_PREFERENCES.md").read_text(encoding="utf-8")
                self.assertIn(learned_rule_text, prefs_md)
                self.assertIn("<!-- momo-fb:start -->", prefs_md)

                # Watermark advanced: immediately re-checking idle consolidation must NOT re-trigger.
                self.assertFalse(consolidator.should_run(base, now_ts=now_ts + 30))

            # Closed loop verification: next generate_today_todos receives the newly learned rule via PROACTIVE_PREFERENCES.md!
            seen_prompts: list[str] = []
            with closing(sqlite3.connect(str(conv_db))) as cdb:
                cdb.execute(
                    "INSERT INTO messages(id, role, content, created_at) VALUES('m_user_1', 'user', '看看今天待办', ?)",
                    (now_ts,),
                )
                cdb.commit()
                ir.generate_today_todos(
                    base,
                    day="2026-12-23",
                    chat_db=cdb,
                    now=now_ts + 60,
                    llm_fn=lambda p: (seen_prompts.append(p) or json.dumps({"work": [], "life": []})),
                )
            self.assertEqual(len(seen_prompts), 1)
            self.assertIn(learned_rule_text, seen_prompts[0])

            # Tombstone protection: if user revokes the learned rule, future consolidations must NEVER resurrect it.
            listed = chat_feedback.list_learned_preferences(base)
            active_rules = [r for r in listed["items"] if r["rule_text"] == learned_rule_text and r["status"] == "active"]
            self.assertEqual(len(active_rules), 1)
            chat_feedback.revoke_learned_preference(base, active_rules[0]["id"], now_ts=now_ts + 120)

            d3_items = store.save_auto_todos(
                "2026-12-23",
                [{"category": "work", "source": "飞书", "title": "群内查M码4", "detail": "@小号查M码", "source_meta": ops_meta}],
                now=now_ts + 180,
            )
            store.dismiss_todo("2026-12-23", d3_items[0]["id"], now=now_ts + 200)
            with patch("memory_review.chat_idle", return_value=True), patch(
                "provider_notice.background_provider_hold", return_value=False
            ):
                res2 = consolidator.consolidate(base, now_ts=now_ts + 240, oneshot_runner=runner)
                self.assertEqual(res2["rules_updated"], 0)
                self.assertGreaterEqual(res2["skipped_guardrail"], 1)
                self.assertNotIn(learned_rule_text, (base / "memories/PROACTIVE_PREFERENCES.md").read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()

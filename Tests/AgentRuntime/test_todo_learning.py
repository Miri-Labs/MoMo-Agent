"""Closed-loop and adversarial regression tests for Today Todo provenance, priors, and chat_feedback distillation."""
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


class _FailingOneshotRunner:
    def complete(self, req):
        raise RuntimeError("simulated provider outage")


class TodoLearningClosedLoopTests(unittest.TestCase):
    def test_prompt_preserves_tail_proactive_preferences_and_schedule_refs_under_large_pack(self) -> None:
        tail_rule = "飞书群聊中仅 @ 他人或机器人且本人未参与的请求默认不记为今日待办"
        long_prefs = "# 主动偏好\n" + ("既有偏好背景描述。" * 420) + f"\n<!-- momo-fb:start -->\n- {tail_rule}\n<!-- momo-fb:end -->\n"
        self.assertGreater(len(long_prefs), 3700)
        self.assertLess(len(long_prefs), 5000)

        base_pack = {
            "situation_and_schedule": {
                "schedule": {
                    "due_reminders": [{"id": "rem_1", "title": "提交报销单"}],
                    "upcoming_events": [{"id": "evt_1", "title": "周会"}],
                }
            },
            "recent_connector_updates": [
                {
                    "ref": "EVIL_FORGED_REF",
                    "connector": "feishu",
                    "type": "feishu_message",
                    "thread_id": "oc_ops",
                    "channel": "飞书群聊 (38人)",
                    "chat_mode": "group",
                    "sender": "赵敏",
                    "mentions_self": False,
                    "mentions_others_only": True,
                    "owner_participated": False,
                    "bot_replied_after": True,
                    "preview": "[赵敏] @运维助手 拉人设admin",
                }
            ],
            "recent_recordings_36h": [{"source_id": "rec_1", "owner_turns": "not-an-int", "transcript_excerpt": "录音片段"}],
            "recent_journals": [{"note": "journal/2026-12/2026-12-23.md", "excerpt": "日志" * 2000}],
            "project_and_core_notes": [{"note": "projects/demo.md", "excerpt": "项目笔记" * 2000}],
            "user_and_core_memory": {"core_memory": "核心记忆" * 2000},
            "proactive_preferences": long_prefs,
        }

        annotated, ref_map = todo_learning.annotate_pack_with_refs(base_pack)
        self.assertIn("c1", ref_map)
        self.assertIn("r1", ref_map)
        self.assertIn("s1", ref_map)
        self.assertIn("s2", ref_map)
        self.assertEqual(ref_map["s1"]["source_kind"], "schedule")
        # Our deterministic ref handle MUST overwrite any colliding `ref` field inside the item.
        self.assertEqual(annotated["recent_connector_updates"][0]["ref"], "c1")

        # Prompt must keep the tail learned rule intact (never head-sliced below PROACTIVE_PREFERENCES_HOT_MAX_CHARS).
        prompt = ir.build_today_todos_prompt("2026-12-23", base_pack, annotated_pack=annotated)
        self.assertIn(tail_rule, prompt)
        self.assertIn('"ref": "c1"', prompt)
        self.assertIn('"ref": "s1"', prompt)
        self.assertIn("归属权门禁", prompt)
        self.assertIn("mentioned_replied_after: true", prompt)

        # Updating PROACTIVE_PREFERENCES.md invalidates evidence_sha256.
        sha1 = ir._compute_today_todos_evidence_sha256(
            "2026-12-23", base_pack, dismissed_or_done=[], active_carried_todos=[], prior_auto_candidates=[], feedback_block="",
        )
        sha2 = ir._compute_today_todos_evidence_sha256(
            "2026-12-23", {**base_pack, "proactive_preferences": "# 偏好\n- 更新后"},
            dismissed_or_done=[], active_carried_todos=[], prior_auto_candidates=[], feedback_block="",
        )
        self.assertNotEqual(sha1, sha2)

    def test_untrusted_llm_source_meta_and_non_string_types_are_rejected(self) -> None:
        ref_map = {"c1": {"source_kind": "email", "connector": "email", "thread_id": "m1"}}
        # Forged source_meta with invalid ref MUST return {}.
        forged = {
            "title": "Fake",
            "ref": "c999",
            "source_meta": {"source_kind": "feishu_message", "thread_id": "oc_spoof", "chat_mode": "p2p"},
        }
        self.assertEqual(todo_learning.resolve_todo_source_meta(forged, ref_map), {})
        # Multi-ref / bracketed ref resolves cleanly to the first valid handle.
        self.assertEqual(todo_learning.resolve_todo_source_meta({"ref": "[c1], c2"}, ref_map), ref_map["c1"])
        # Non-string values for string keys must be dropped rather than stringified.
        clean = todo_learning.normalize_source_meta({
            "source_kind": ["bad"],
            "connector": {"bad": 1},
            "thread_id": True,
            "chat_mode": 123,
            "mentions_self": True,
        })
        self.assertEqual(clean, {"mentions_self": True})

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
                            "channel": "飞书群聊 (运营38人)",
                            "chat_mode": "group",
                            "sender": "林雪",
                            "mentions_self": False,
                            "mentions_others_only": True,
                            "owner_participated": False,
                            "bot_replied_after": True,
                            "preview": "[林雪] @运维助手 查工单",
                        },
                        {
                            "connector": "feishu",
                            "type": "feishu_message",
                            "thread_id": "oc_dm_peer",
                            "channel": "飞书私聊 (周宁)",
                            "chat_mode": "p2p",
                            "sender": "周宁",
                            "awaiting_reply": True,
                            "owner_participated": True,
                            "preview": "[周宁] 麻烦确认方案",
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
                            {"title": "查询工单状态", "detail": "群内 @ 请求", "source": "飞书", "ref": "c1"},
                            {"title": "回复周宁确认方案", "detail": "私聊确认方案", "source": "飞书", "ref": "c2"},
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
            store.dismiss_todo("2026-12-23", by_title["查询工单状态"]["id"], now=1_798_000_010.0)
            store.toggle_todo("2026-12-23", by_title["回复周宁确认方案"]["id"], True, now=1_798_000_020.0)

            with closing(store._connect()) as conn:
                rows = {
                    r["title"]: dict(r)
                    for r in conn.execute("SELECT title, detail, source_meta, action FROM todo_feedback").fetchall()
                }
            m1 = json.loads(rows["查询工单状态"]["source_meta"])
            self.assertEqual(m1["thread_id"], "oc_ops_group")
            self.assertEqual(m1["chat_mode"], "group")
            self.assertTrue(m1["mentions_others_only"])
            self.assertTrue(m1["bot_replied_after"])
            self.assertEqual(rows["查询工单状态"]["detail"], "群内 @ 请求")

            m2 = json.loads(rows["回复周宁确认方案"]["source_meta"])
            self.assertEqual(m2["thread_id"], "oc_dm_peer")
            self.assertEqual(m2["chat_mode"], "p2p")

    def test_empirical_priors_cross_day_vs_same_day_unifies_bot_replied_and_excludes_manual(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            store = ir.InterestReadingStore(Path(tmp))
            day1_ts = 1_797_900_000.0
            day2_ts = day1_ts + 86400.0

            ops_meta_bot = {
                "source_kind": "feishu_message",
                "connector": "feishu",
                "thread_id": "oc_ops_38",
                "channel": "飞书群聊 (运营38人)",
                "chat_mode": "group",
                "mentions_self": False,
                "mentions_others_only": True,
                "owner_participated": False,
                "bot_replied_after": True,
            }
            ops_meta_plain = {k: v for k, v in ops_meta_bot.items() if k != "bot_replied_after"}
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
            same_day_meta = {
                "source_kind": "email",
                "connector": "email",
                "thread_id": "mail_cc_thread",
                "channel": "me@example.com/INBOX",
                "addressed_to_self": False,
            }

            # Split 2+2 across bot_replied_after=True/False across 2 days -> MUST unify into 4 dismissals in one slice!
            d1 = store.save_auto_todos(
                "2026-12-22",
                [
                    {"category": "work", "source": "飞书", "title": "运营群工单0", "detail": "@助手0", "source_meta": ops_meta_bot},
                    {"category": "work", "source": "飞书", "title": "运营群工单1", "detail": "@助手1", "source_meta": ops_meta_plain},
                    {"category": "work", "source": "飞书", "title": "核心群交付0", "detail": "亲自承诺0", "source_meta": core_group_meta},
                    {"category": "work", "source": "飞书", "title": "核心群交付1", "detail": "亲自承诺1", "source_meta": core_group_meta},
                ],
                now=day1_ts,
            )
            for it in d1:
                if it["title"].startswith("运营"):
                    store.dismiss_todo("2026-12-22", it["id"], now=day1_ts + 10)
                else:
                    store.toggle_todo("2026-12-22", it["id"], True, now=day1_ts + 20)

            d2 = store.save_auto_todos(
                "2026-12-23",
                [
                    {"category": "work", "source": "飞书", "title": "运营群工单2", "detail": "@助手2", "source_meta": ops_meta_bot},
                    {"category": "work", "source": "飞书", "title": "运营群工单3", "detail": "@助手3", "source_meta": ops_meta_plain},
                    {"category": "work", "source": "飞书", "title": "核心群交付2", "detail": "亲自承诺2", "source_meta": core_group_meta},
                    {"category": "work", "source": "邮件", "title": "抄送邮件0", "detail": "仅抄送", "source_meta": same_day_meta},
                    {"category": "work", "source": "邮件", "title": "抄送邮件1", "detail": "仅抄送", "source_meta": same_day_meta},
                    {"category": "work", "source": "邮件", "title": "抄送邮件2", "detail": "仅抄送", "source_meta": same_day_meta},
                ],
                now=day2_ts,
            )
            for it in d2:
                if it["title"].startswith(("运营", "抄送")):
                    store.dismiss_todo("2026-12-23", it["id"], now=day2_ts + 10)
                else:
                    store.toggle_todo("2026-12-23", it["id"], True, now=day2_ts + 20)

            # Manual todos added & dismissed by the user must NEVER create negative extraction priors.
            for idx in range(3):
                m_day = "2026-12-22" if idx < 2 else "2026-12-23"
                m_ts = day1_ts + 30 + idx if idx < 2 else day2_ts + 30
                m_item = store.add_manual_todo(m_day, "work", f"我自己记的临时项{idx}", now=m_ts)
                store.dismiss_todo(m_day, m_item["id"], now=m_ts + 5)

            block = store.build_todo_feedback_prompt_block(21, now=day2_ts + 100)
            self.assertIn("切片「飞书群聊·仅@他人」：采纳/完成 0 次，删除 4 次 → 强负向先验", block)
            self.assertIn("会话「飞书群聊 (运营38人)」(thread_id=oc_ops_38)：采纳/完成 0 次，删除 4 次 → 强负向会话", block)
            self.assertIn("切片「飞书群聊·本人参与」：采纳/完成 3 次，删除 0 次 → 正向先验", block)
            # Same-day 3 dismissals get `近期连续删除` (not immediately cross-day `强负向先验`).
            self.assertIn("切片「邮件·非直发/抄送」：采纳/完成 0 次，删除 3 次 → 近期连续删除", block)
            self.assertNotIn("切片「手动添加」", block)

    def test_closed_loop_direct_landing_guardrails_poisoning_and_persistence_retry(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            conn_cfg = momo_agent.initialize(base, 19865)
            conv_db = base / "runtime/conversation.sqlite"
            pstore = ProductStore(conv_db, conn_cfg)
            ensure_chat_feedback_schema(pstore.db, db_path=conv_db)
            pstore.db.commit()
            pstore.db.close()
            (base / "memories").mkdir(parents=True, exist_ok=True)
            (base / "memories/PROACTIVE_PREFERENCES.md").write_text("# 主动偏好\n", encoding="utf-8")

            store = ir.InterestReadingStore(base)
            day1_ts = 1_797_800_000.0
            day2_ts = day1_ts + 86400.0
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

            # Also seed 3 cross-day reading_feedback dismissals + 3 cross-day manual todo dismissals:
            # NEITHER may auto-wake or bypass pending proposals into PROACTIVE_PREFERENCES.md!
            with closing(store._connect()) as iconn, iconn:
                for i, rts in enumerate((day1_ts + 10, day1_ts + 20, day2_ts + 10)):
                    iconn.execute(
                        """INSERT INTO reading_feedback(day, item_id, title, url, canonical_url, topic_slug, action, created_at)
                           VALUES(?, ?, ?, ?, ?, 'ai-hype', 'dismissed', ?)""",
                        ("2026-12-21" if i < 2 else "2026-12-22", f"r_{i}", f"Hype {i}", f"https://example.com/{i}", f"https://example.com/{i}", rts),
                    )
            for i, mts in enumerate((day1_ts + 30, day1_ts + 40, day2_ts + 30)):
                m_day = "2026-12-21" if i < 2 else "2026-12-22"
                m = store.add_manual_todo(m_day, "work", f"手动临时项{i}", now=mts)
                store.dismiss_todo(m_day, m["id"], now=mts + 5)

            # Day 1: 2 structured todo dismissals -> must NOT wake consolidator yet.
            d1_items = store.save_auto_todos(
                "2026-12-21",
                [
                    {"category": "work", "source": "飞书", "title": "群内查工单1", "detail": "@助手查工单", "source_meta": ops_meta},
                    {"category": "work", "source": "飞书", "title": "群内拉人1", "detail": "@助手设admin", "source_meta": ops_meta},
                ],
                now=day1_ts,
            )
            for it in d1_items:
                store.dismiss_todo("2026-12-21", it["id"], now=day1_ts + 60)

            consolidator = chat_feedback.FeedbackConsolidator()
            with patch("memory_review.chat_idle", return_value=True), patch(
                "provider_notice.background_provider_hold", return_value=False
            ):
                self.assertFalse(consolidator.should_run(base, now_ts=day2_ts + 40))

            # Day 2: 3rd structured todo dismissal across 2 days -> MUST wake!
            d2_items = store.save_auto_todos(
                "2026-12-22",
                [{"category": "work", "source": "飞书", "title": "群内产品问询", "detail": "@助手问答", "source_meta": ops_meta}],
                now=day2_ts,
            )
            store.dismiss_todo("2026-12-22", d2_items[0]["id"], now=day2_ts + 60)

            expected_topic = todo_learning.derive_todo_feedback_topic("work", ops_meta)
            self.assertEqual(expected_topic, "todo:work:feishu:group:mentions_others")
            bucket_key = f"reading_todo:auxiliary:negative:{expected_topic}"
            learned_rule_text = "飞书群聊中仅 @ 他人或机器人且本人未参与的请求默认不记为今日待办，仅明确 @ 本人或本人承诺时例外"
            reading_rule_text = "减少推荐 AI 炒作类新闻阅读卡片"

            with patch("memory_review.chat_idle", return_value=True), patch(
                "provider_notice.background_provider_hold", return_value=False
            ):
                self.assertTrue(consolidator.should_run(base, now_ts=now_ts))

                # 1. Markdown write failure MUST NOT advance watermark (should_run stays True for retry!).
                todo_runner = _FakeOneshotRunner([
                    {
                        "op": "add_proposal",
                        "bucket_key": bucket_key,
                        "topic": expected_topic,
                        "rule_text": learned_rule_text,
                        "target_file": "PROACTIVE_PREFERENCES.md",
                        "category": "decision",
                        "source_tag": "今日待办反馈(未带来自)",  # intentionally malformed to test normalization!
                        "evidence_quote": "多次右滑删除群内仅@他人的请求",
                    }
                ])
                with patch.object(chat_feedback, "_upsert_rule_in_markdown_detailed", return_value=(False, [], "disk full")):
                    res_io = consolidator.consolidate(base, now_ts=now_ts, oneshot_runner=todo_runner)
                self.assertEqual(res_io["status"], "persistence_failed")
                self.assertTrue(consolidator.should_run(base, now_ts=now_ts + 10))

                # 2. Succeed: structured todo rule lands DIRECTLY as active, while reading:* stays a pending proposal!
                mixed_runner = _FakeOneshotRunner([
                    todo_runner.ops[0],
                    {
                        "op": "add_proposal",
                        "bucket_key": "reading_todo:auxiliary:negative:reading:ai-hype",
                        "topic": "reading:ai-hype",
                        "rule_text": reading_rule_text,
                        "target_file": "PROACTIVE_PREFERENCES.md",
                        "category": "decision",
                        "source_tag": "来自今日阅读反馈",
                        "evidence_quote": "连续删除 ai-hype 阅读卡片",
                    },
                ])
                res = consolidator.consolidate(base, now_ts=now_ts + 20, oneshot_runner=mixed_runner)
                self.assertEqual(res["status"], "done")
                self.assertEqual(res["rules_updated"], 1)
                self.assertEqual(res["proposals_added"], 1)

                prefs_md = (base / "memories/PROACTIVE_PREFERENCES.md").read_text(encoding="utf-8")
                self.assertIn(learned_rule_text, prefs_md)
                self.assertNotIn(reading_rule_text, prefs_md, "reading:* must NEVER bypass proposals into PROACTIVE_PREFERENCES.md")
                self.assertFalse(consolidator.should_run(base, now_ts=now_ts + 30))

                # 3. Normalized source_tag must NOT trigger false user_edited=1 on sync_user_markdown_deletions,
                #    and supersede_rule must succeed without priority deadlock!
                sync_res = chat_feedback.sync_user_markdown_deletions(base, now_ts=now_ts + 35)
                self.assertEqual(sync_res.get("edited", 0), 0)
                listed = chat_feedback.list_learned_preferences(base)
                active_rule = next(r for r in listed["items"] if r["rule_text"] == learned_rule_text)
                self.assertFalse(active_rule["user_edited"])

                updated_rule_text = "飞书群聊中仅 @ 他人或机器人且本人未参与的工单默认跳过，明确 @ 本人或本人承诺时正常提取"
                d2b = store.save_auto_todos(
                    "2026-12-23",
                    [{"category": "work", "source": "飞书", "title": "群内查工单4", "detail": "@助手查工单", "source_meta": ops_meta}],
                    now=now_ts + 40,
                )
                store.dismiss_todo("2026-12-23", d2b[0]["id"], now=now_ts + 45)
                sup_runner = _FakeOneshotRunner([
                    {
                        "op": "supersede_rule",
                        "bucket_key": bucket_key,
                        "topic": expected_topic,
                        "old_rule_id": active_rule["id"],
                        "rule_text": updated_rule_text,
                        "target_file": "PROACTIVE_PREFERENCES.md",
                        "source_tag": "今日待办强化",
                    }
                ])
                res_sup = consolidator.consolidate(base, now_ts=now_ts + 50, oneshot_runner=sup_runner)
                self.assertEqual(res_sup["rules_updated"], 1)
                self.assertIn(updated_rule_text, (base / "memories/PROACTIVE_PREFERENCES.md").read_text(encoding="utf-8"))

            # 4. latest_context_activity_ts reflects PROACTIVE_PREFERENCES.md mtime, and next generate_today_todos receives it.
            self.assertGreater(ir.latest_context_activity_ts(base), 0.0)
            seen_prompts: list[str] = []
            with closing(sqlite3.connect(str(conv_db))) as cdb:
                cdb.execute("INSERT INTO messages(id, role, content, created_at) VALUES('m_user_1', 'user', '看看今天待办', ?)", (now_ts,))
                cdb.commit()
                ir.generate_today_todos(
                    base,
                    day="2026-12-23",
                    chat_db=cdb,
                    now=now_ts + 60,
                    llm_fn=lambda p: (seen_prompts.append(p) or json.dumps({"work": [], "life": []})),
                )
            self.assertEqual(len(seen_prompts), 1)
            self.assertIn(updated_rule_text, seen_prompts[0])

            # 5. Tombstone protection: revoking blocks resurrection of the revoked rule text.
            chat_feedback.revoke_learned_preference(base, active_rule["id"], now_ts=now_ts + 120)
            d3 = store.save_auto_todos(
                "2026-12-23",
                [{"category": "work", "source": "飞书", "title": "群内查工单5", "detail": "@助手查工单", "source_meta": ops_meta}],
                now=now_ts + 150,
            )
            store.dismiss_todo("2026-12-23", d3[0]["id"], now=now_ts + 160)
            revoked_replay_runner = _FakeOneshotRunner([
                {
                    "op": "add_proposal",
                    "bucket_key": bucket_key,
                    "topic": expected_topic,
                    "rule_text": updated_rule_text,
                    "target_file": "PROACTIVE_PREFERENCES.md",
                    "category": "decision",
                    "source_tag": "来自今日待办反馈",
                }
            ])
            with patch("memory_review.chat_idle", return_value=True), patch(
                "provider_notice.background_provider_hold", return_value=False
            ):
                res_rev = consolidator.consolidate(base, now_ts=now_ts + 180, oneshot_runner=revoked_replay_runner)
                self.assertEqual(res_rev["rules_updated"], 0)
                self.assertNotIn(updated_rule_text, (base / "memories/PROACTIVE_PREFERENCES.md").read_text(encoding="utf-8"))

            # 6. Poison-pill stops infinite retry when max_undistilled_seq == 0 and LLM repeatedly fails.
            d4 = store.save_auto_todos(
                "2026-12-23",
                [{"category": "work", "source": "飞书", "title": "群内查工单6", "detail": "@助手查工单", "source_meta": ops_meta}],
                now=now_ts + 220,
            )
            store.dismiss_todo("2026-12-23", d4[0]["id"], now=now_ts + 230)
            with patch("memory_review.chat_idle", return_value=True), patch(
                "provider_notice.background_provider_hold", return_value=False
            ):
                fail_runner = _FailingOneshotRunner()
                r1 = consolidator.consolidate(base, now_ts=now_ts + 240, oneshot_runner=fail_runner)
                r2 = consolidator.consolidate(base, now_ts=now_ts + 250, oneshot_runner=fail_runner)
                r3 = consolidator.consolidate(base, now_ts=now_ts + 260, oneshot_runner=fail_runner)
                self.assertEqual(r1["status"], "failed")
                self.assertEqual(r2["status"], "failed")
                self.assertEqual(r3["status"], "poisoned")
                self.assertFalse(consolidator.should_run(base, now_ts=now_ts + 90_000))


if __name__ == "__main__":
    unittest.main()

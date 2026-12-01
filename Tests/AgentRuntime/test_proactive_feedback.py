"""Deterministic unit tests for Proactive Engagement Feedback, [deposited] silent archiving,
momo-choices preservation, and morning briefing greeting filtering."""
from __future__ import annotations

import json
from pathlib import Path
import sqlite3
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]
for extra in (
    ROOT / "Apps/MacApp/Runtime",
    ROOT / "Apps/MacApp/Context",
    ROOT / "Apps/MacApp/Memory",
    ROOT / "Apps/MacApp/Shared",
    ROOT / "Tests/AgentRuntime",
):
    if str(extra) not in sys.path:
        sys.path.insert(0, str(extra))

from conversation_store import ProductStore
import momo_agent
from life_pulse import (
    compute_proactive_engagement_feedback,
    compute_proactive_engagement_records,
    extract_choice_reply_texts,
    format_proactive_feedback_lines,
    is_deposited_summary,
    strip_choice_blocks,
)
import morning_briefing
from superagent_gateway import BridgeStore, SuperAgentGateway


def _parse_choice_spec_parity(raw_text: str) -> dict | None:
    """Python parity mirror of `Apps/iPhoneApp/Features/Assistant/Rendering/Web/chat-core.js:parseChoiceSpec`."""
    if not isinstance(raw_text, str) or not raw_text.strip():
        return None
    try:
        parsed = json.loads(raw_text.strip())
    except Exception:
        return None
    if not isinstance(parsed, dict):
        return None
    raw_options = parsed.get("options") if isinstance(parsed.get("options"), list) else []
    options = []
    for entry in raw_options:
        if len(options) >= 12:
            break
        if isinstance(entry, str):
            label = entry.strip()
            if label:
                options.append({"label": label, "detail": "", "reply": label})
        elif isinstance(entry, dict):
            label = str(entry.get("label") or entry.get("title") or entry.get("text") or "").strip()
            if not label:
                continue
            detail = str(entry.get("detail") or entry.get("subtitle") or entry.get("meta") or "").strip()
            reply = str(entry.get("reply") or label).strip() or label
            options.append({"label": label, "detail": detail, "reply": reply})
    if not options:
        return None
    multi = (
        parsed.get("multi") is not False
        and parsed.get("multi_select") is not False
        and parsed.get("single") is not True
    )
    return {
        "title": str(parsed.get("title") or parsed.get("question") or "").strip(),
        "multi": multi,
        "options": options,
        "submitLabel": str(parsed.get("submit_label") or parsed.get("submitLabel") or "").strip() or "发送回复",
        "dismissLabel": str(parsed.get("dismiss_label") or parsed.get("dismissLabel") or "").strip() or "先不用",
    }


def _init_stores(data_dir: Path) -> tuple[ProductStore, BridgeStore]:
    conn = momo_agent.initialize(data_dir, 19888)
    store = ProductStore(data_dir / "runtime" / "conversation.sqlite", conn)
    bridge = BridgeStore(data_dir / "superagent" / "bridge.sqlite")
    return store, bridge


class ProactiveEngagementFeedbackTests(unittest.TestCase):
    def test_engagement_classification_replied_choice_seen_unopened_pending_and_excludes_explicit(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            data = Path(tmp) / "Agent"
            now = 1_800_000_000.0
            store, bridge = _init_stores(data)
            try:
                choice_card = (
                    "看到飞书把评审挪到明天 15:00 了，你日历正好空着，要我顺手改上吗？\n"
                    "```momo-choices\n"
                    '{"title":"同步日历","multi":false,"options":['
                    '{"label":"同步更新到 15:00","reply":"帮我改到明天 15:00"},'
                    '{"label":"先不用","reply":"先不改"}'
                    "]}\n"
                    "```"
                )
                # 1. Explicit assistant message (must be ignored by proactive engagement stats)
                store.db.execute(
                    "INSERT INTO messages(id, role, content, attachments_json, run_id, source_key, created_at) VALUES(?,?,?,?,?,?,?)",
                    ("m_exp", "assistant", "这是显式聊天回复", None, "run_momo_explicit1", "superagent:e1", now - 20000),
                )
                # 2. Proactive push #1: choice card, user replies AFTER push #2 arrives (delayed option match!)
                store.db.execute(
                    "INSERT INTO messages(id, role, content, attachments_json, run_id, source_key, created_at) VALUES(?,?,?,?,?,?,?)",
                    ("m_p1", "assistant", choice_card, None, "run_proactive_t1111111111111111", "superagent:p1", now - 18000),
                )
                bridge.db.execute(
                    "INSERT INTO outbound_receipts(id, kind, channel_id, ticket_id, message_id, created_at) VALUES(?,?,?,?,?,?)",
                    ("out_1", "result", "momo:pulse", "ticket_choice_1", "m_p1", now - 18000),
                )
                # 3. Proactive push #2: .md attachment, seen by user, no reply -> seen_no_reply
                att = json.dumps([{"name": "概念测试验收卡.md", "kind": "file"}], ensure_ascii=False)
                store.db.execute(
                    "INSERT INTO messages(id, role, content, attachments_json, run_id, source_key, created_at) VALUES(?,?,?,?,?,?,?)",
                    ("m_p2", "assistant", "已整理一页验收卡，点开卡片可看。", att, "run_proactive_t2222222222222222", "superagent:p2", now - 15000),
                )
                bridge.db.execute(
                    "INSERT INTO outbound_receipts(id, kind, channel_id, ticket_id, message_id, created_at) VALUES(?,?,?,?,?,?)",
                    ("out_2", "result", "momo:transcript", "ticket_slop_2", "m_p2", now - 15000),
                )
                # 4. User taps the choice option from push #1
                store.db.execute(
                    "INSERT INTO messages(id, role, content, attachments_json, run_id, source_key, created_at) VALUES(?,?,?,?,?,?,?)",
                    ("m_u1", "user", "帮我改到明天 15:00", None, "run_momo_u1", "user:u1", now - 14000),
                )
                # 5. Proactive push #3: urgent alert, direct user reply within 4h -> replied
                store.db.execute(
                    "INSERT INTO messages(id, role, content, attachments_json, run_id, source_key, created_at) VALUES(?,?,?,?,?,?,?)",
                    ("m_p3", "assistant", "你在大群发了测试密码，快撤回！", None, "run_proactive_t3333333333333333", "superagent:p3", now - 12000),
                )
                store.db.execute(
                    "INSERT INTO messages(id, role, content, attachments_json, run_id, source_key, created_at) VALUES(?,?,?,?,?,?,?)",
                    ("m_u2", "user", "已撤回重置，谢啦", None, "run_momo_u2", "user:u2", now - 11500),
                )
                # 6. Proactive push #4: unopened (>2h old, seq > through_seq) with .md attachment
                att2 = json.dumps([{"name": "线上巡检卡.md", "kind": "file"}], ensure_ascii=False)
                store.db.execute(
                    "INSERT INTO messages(id, role, content, attachments_json, run_id, source_key, created_at) VALUES(?,?,?,?,?,?,?)",
                    ("m_p4", "assistant", "已整理巡检卡", att2, "run_proactive_t4444444444444444", "superagent:p4", now - 9000),
                )
                # 7. Proactive push #5: brand new (5 min ago) -> pending
                store.db.execute(
                    "INSERT INTO messages(id, role, content, attachments_json, run_id, source_key, created_at) VALUES(?,?,?,?,?,?,?)",
                    ("m_p5", "assistant", "刚刚推送的一条消息", None, "run_proactive_t5555555555555555", "superagent:p5", now - 300),
                )
                read_seq = store.db.execute("SELECT seq FROM messages WHERE id='m_u2'").fetchone()[0]
                store.db.execute("INSERT INTO reads(device, through_seq) VALUES(?,?)", ("iphone-1", read_seq))
                store.db.commit()
                bridge.db.commit()
            finally:
                store.db.close()
                bridge.db.close()

            recs = compute_proactive_engagement_records(data, now_ts=now, lookback_days=7)
            by_id = {r["message_id"]: r for r in recs}
            self.assertNotIn("m_exp", by_id)
            self.assertEqual(by_id["m_p1"]["engagement"], "replied")
            self.assertEqual(by_id["m_p1"]["ticket_id"], "ticket_choice_1")
            self.assertTrue(by_id["m_p1"]["has_choice_card"])
            self.assertNotIn("momo-choices", by_id["m_p1"]["preview"])
            self.assertEqual(by_id["m_p2"]["engagement"], "seen_no_reply")
            self.assertTrue(by_id["m_p2"]["has_attachment"])
            self.assertEqual(by_id["m_p3"]["engagement"], "replied")
            self.assertEqual(by_id["m_p4"]["engagement"], "unopened")
            self.assertEqual(by_id["m_p5"]["engagement"], "pending")

            fb = compute_proactive_engagement_feedback(data, now_ts=now, lookback_days=7)
            self.assertIsNotNone(fb)
            self.assertEqual(fb["delivered_count"], 5)
            self.assertEqual(fb["replied_count"], 2)
            self.assertEqual(fb["seen_no_reply_count"], 1)
            self.assertEqual(fb["unopened_count"], 1)
            self.assertEqual(fb["attachment_ignored_count"], 2)

            lines = format_proactive_feedback_lines(fb)
            joined = "\n".join(lines)
            self.assertIn("共推送 5 条", joined)
            self.assertIn("概念测试验收卡.md", joined)
            self.assertIn("已撤回重置，谢啦", joined)

    def test_choice_block_stripping_extraction_and_parity(self) -> None:
        raw = (
            "要不要把这几个噪音群静默归档？\n"
            "```momo-choices\n"
            '{"title":"选择降级来源","multi":true,"options":['
            '{"label":"园区物业","detail":"14封","reply":"归档园区物业"},'
            '{"label":"营销周报","reply":"归档营销周报"}'
            '],"submit_label":"确认","dismiss_label":"先不用"}\n'
            "```\n"
        )
        self.assertEqual(strip_choice_blocks(raw), "要不要把这几个噪音群静默归档？")
        self.assertEqual(extract_choice_reply_texts(raw), ["归档园区物业", "归档营销周报"])
        spec = _parse_choice_spec_parity(raw.split("```momo-choices\n", 1)[1].rsplit("```", 1)[0])
        self.assertIsNotNone(spec)
        self.assertTrue(spec["multi"])
        self.assertEqual(len(spec["options"]), 2)
        self.assertEqual(spec["options"][0]["reply"], "归档园区物业")


class DepositedAndGatewaySafetyTests(unittest.TestCase):
    def test_deposited_detection_and_work_item_projection(self) -> None:
        self.assertTrue(is_deposited_summary("[deposited] 已静默更新 memories/projects/eval.md"))
        self.assertTrue(is_deposited_summary("  [DEPOSITED] silent memory note"))
        self.assertFalse(is_deposited_summary("Dropped because duplicate"))
        self.assertFalse(is_deposited_summary(""))

        with tempfile.TemporaryDirectory() as tmp:
            data = Path(tmp) / "Agent"
            store, bridge = _init_stores(data)
            try:
                gw = SuperAgentGateway.__new__(SuperAgentGateway)
                gw.data = data
                gw.store = store
                gw.bridge = bridge
                gw.dsh_work_dir = data / "superagent/work"
                gw._cached_tickets = []
                gw._cached_decisions = []
                gw._source_meta_cache = {}
                gw.dsh_ready = False

                deposited_ticket = {
                    "id": "t_dep_01",
                    "title": "沉淀概念测试背景",
                    "state": "ended",
                    "stage": "ended",
                    "strength": "inferred",
                    "ended": {"outcome": "dropped", "at": "2026-12-01T10:00:00Z"},
                    "updatedAt": "2026-12-01T10:00:00Z",
                    "createdAt": "2026-12-01T09:58:00Z",
                    "report": {"state": "dropped", "summary": "[deposited] 已静默更新 memories/projects/concept.md"},
                    "threads": ["momo:transcript:rec-1:s0"],
                }
                proj = gw._project_ticket_work(deposited_ticket, allow_ended=True)
                self.assertIsNotNone(proj)
                self.assertEqual(proj["state"], "completed")
                self.assertEqual(proj["native_state"], "proactive:deposited")
                self.assertIn("[deposited]", proj["summary"])

                regular_dropped = dict(
                    deposited_ticket,
                    id="t_drop_02",
                    report={"state": "dropped", "summary": "无需打扰"},
                )
                proj2 = gw._project_ticket_work(regular_dropped, allow_ended=True)
                self.assertIsNotNone(proj2)
                self.assertEqual(proj2["state"], "dropped")
                self.assertEqual(proj2["native_state"], "proactive:dropped")
            finally:
                store.db.close()
                bridge.db.close()

    def test_clean_outbound_reply_text_preserves_momo_choices_json_intact(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            data = Path(tmp) / "Agent"
            ws = data / "workspace"
            ws.mkdir(parents=True, exist_ok=True)
            gw = SuperAgentGateway.__new__(SuperAgentGateway)
            gw.data = data
            gw.dsh_work_dir = data / "superagent" / "work"
            gw.dsh_work_dir.mkdir(parents=True, exist_ok=True)

            sample_path = str(ws / "pr23-check" / "analysis.md")
            text = (
                f"已经查清 PR #23 的漂移原因，完整对比见 `{sample_path}`。\n\n"
                "```momo-choices\n"
                '{"title":"下一步怎么做？","multi":false,"options":['
                '{"label":"开独立分支修复","detail":"不动主分支","reply":"帮我在独立分支修好并跑单测"},'
                '{"label":"先记待办","reply":"先帮我记成待办"}'
                '],"dismiss_label":"知道就行"}\n'
                "```"
            )
            cleaned = gw._clean_outbound_reply_text(text, [{"name": "analysis.md", "path": sample_path}])
            self.assertNotIn(sample_path, cleaned)
            self.assertIn("```momo-choices", cleaned)
            json_body = cleaned.split("```momo-choices\n", 1)[1].rsplit("```", 1)[0]
            spec = _parse_choice_spec_parity(json_body)
            self.assertIsNotNone(spec)
            self.assertEqual(len(spec["options"]), 2)
            self.assertEqual(spec["options"][0]["reply"], "帮我在独立分支修好并跑单测")

    def test_recent_proactive_ticket_summaries_marks_deposited_and_engagement(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            data = Path(tmp) / "Agent"
            now = time.time()
            store, bridge = _init_stores(data)
            try:
                att = json.dumps([{"name": "回归卡.md", "kind": "file"}], ensure_ascii=False)
                store.db.execute(
                    "INSERT INTO messages(id, role, content, attachments_json, run_id, source_key, created_at) VALUES(?,?,?,?,?,?,?)",
                    ("m_slop", "assistant", "给你整理了一页回归卡", att, "run_proactive_t_pushed_1", "superagent:s1", now - 5400),
                )
                bridge.db.execute(
                    "INSERT INTO outbound_receipts(id, kind, channel_id, ticket_id, message_id, created_at) VALUES(?,?,?,?,?,?)",
                    ("out_s1", "result", "momo:transcript", "t_pushed_1", "m_slop", now - 5400),
                )
                seq = store.db.execute("SELECT seq FROM messages WHERE id='m_slop'").fetchone()[0]
                store.db.execute("INSERT INTO reads(device, through_seq) VALUES(?,?)", ("iphone-1", seq))
                store.db.commit()
                bridge.db.commit()
            finally:
                store.db.close()
                bridge.db.close()

            gw = SuperAgentGateway.__new__(SuperAgentGateway)
            gw.data = data
            now_iso = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now - 600))
            gw._cached_tickets = [
                {
                    "id": "t_dep_abc",
                    "title": "静默归档讨论背景",
                    "state": "ended",
                    "ended": {"outcome": "dropped", "at": now_iso},
                    "updatedAt": now_iso,
                    "strength": "inferred",
                    "report": {"state": "dropped", "summary": "[deposited] 已静默更新 memories/projects/x.md"},
                    "threads": ["momo:transcript:rec-99:s0"],
                },
                {
                    "id": "t_pushed_1",
                    "title": "回归测试一页卡",
                    "state": "ended",
                    "ended": {"outcome": "completed", "at": now_iso},
                    "updatedAt": now_iso,
                    "strength": "inferred",
                    "threads": ["momo:transcript:rec-98:s0"],
                },
            ]
            items = gw._recent_proactive_ticket_summaries(source_id="rec-99", now=now, max_items=6)
            by_id = {it["id"]: it for it in items}
            self.assertEqual(by_id["t_dep_abc"]["status"], "deposited")
            self.assertTrue(by_id["t_dep_abc"]["same_source"])
            self.assertEqual(by_id["t_pushed_1"]["user_engagement"], "seen_no_reply")
            self.assertTrue(by_id["t_pushed_1"]["has_attachment"])


class MorningBriefingGreetingFilterTests(unittest.TestCase):
    def test_trivial_short_greeting_is_skipped_in_fallback_snippet(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            data = Path(tmp) / "Agent"
            now = time.time()
            store, bridge = _init_stores(data)
            (data / "context").mkdir(parents=True, exist_ok=True)
            try:
                store.db.execute(
                    "INSERT INTO messages(id, role, content, run_id, source_key, created_at) VALUES(?,?,?,?,?,?)",
                    ("u_hi", "user", "嗨", "run_1", "user:1", now - 3600),
                )
                store.db.commit()
                pack = morning_briefing.build_holistic_briefing_pack(data, store.db, now=now)
                self.assertNotIn("「嗨」", pack["fallback"])

                store.db.execute(
                    "INSERT INTO messages(id, role, content, run_id, source_key, created_at) VALUES(?,?,?,?,?,?)",
                    ("u_real", "user", "帮我复查下周五合同里的赔偿条款", "run_2", "user:2", now - 1800),
                )
                store.db.commit()
                pack2 = morning_briefing.build_holistic_briefing_pack(data, store.db, now=now)
                self.assertIn("帮我复查下周五合同里的赔偿条款", pack2["fallback"])
            finally:
                store.db.close()
                bridge.db.close()


if __name__ == "__main__":
    unittest.main()

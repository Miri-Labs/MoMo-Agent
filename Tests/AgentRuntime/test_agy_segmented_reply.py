"""Unit and HTTP/SSE integration tests for AGY Muse-style segmented multi-bubble replies."""
from __future__ import annotations

import asyncio
import json
import os
from pathlib import Path
import random
import socket
import sys
import tempfile
import time
import unittest
import uuid

from aiohttp.test_utils import TestClient, TestServer

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Apps/MacApp/Runtime"))
sys.path.insert(0, str(ROOT / "Apps/MacApp/Context"))

from backends.agy import (
    SEGMENTED_REPLY_ENV,
    SEGMENTED_REPLY_PROMPT_HINT,
    SEGMENTED_REPLY_WAIT_REASON,
    AgyAcpClient,
    AgyGateway,
    AgyWorkerRunner,
    SegmentedReplyConfig,
    StreamingBubbleChunker,
    build_proactive_orchestrator_system_prompt,
    compute_bubble_delay,
    has_explicit_break,
    load_segmented_reply_config,
    sanitize_message_breaks,
    should_bypass_segmentation,
    split_into_bubbles,
    stitch_assistant_turns,
)
from superagent_runtime import MOMO_PROMPT_CONFIG
import momo_agent

SEGMENTED_FAKE_ACP_SERVER = r'''
import json, sys, threading, time

sessions = {}
cancelled = set()
write_lock = threading.Lock()

def emit(obj):
    with write_lock:
        sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
        sys.stdout.flush()

def emit_chunk(sid, text):
    emit({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": sid,
            "update": {
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": text},
            },
        },
    })

def handle_prompt(rid, params):
    sid = params["sessionId"]
    raw_text = " ".join(b.get("text", "") for b in (params.get("prompt") or []) if isinstance(b, dict))
    text = raw_text.split("[用户本轮消息]", 1)[-1].strip() if "[用户本轮消息]" in raw_text else raw_text

    if "SHORT_SINGLE" in text:
        emit_chunk(sid, "在的在的～刚忙完手头那件事，有什么想聊的？")
    elif "SHORT_TWO_LINE_GREETING" in text:
        emit_chunk(sid, "在的呀～\n\n找我有啥事？")
    elif "MULTI_STREAM" in text:
        emit_chunk(sid, "在的呀～刚还在帮你盯进度呢。\n\n")
        emit_chunk(sid, "分段回复的核心其实就是把模型输出按意群拆成 2 到 3 个短气泡，中间保留三点波动。\n\n")
        time.sleep(0.20)
        if sid in cancelled:
            cancelled.discard(sid)
            emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "cancelled"}})
            return
        emit_chunk(sid, "你现在看到的这条就是真流式逐条发出来的，手感还自然吗？")
    elif "CODE_BYPASS" in text:
        emit_chunk(sid, "给你一个最小示例：\n\n")
        time.sleep(0.05)
        emit_chunk(sid, "```python\ndef hello():\n    return 'muse'\n```\n\n这样代码块绝不会被拆断。")
    elif "CHOICES_BYPASS" in text:
        emit_chunk(sid, "已经帮你核实完明天下午的空档啦。\n\n")
        time.sleep(0.05)
        emit_chunk(sid, '```momo-choices\n{"kind":"decision","title":"要同步进日历吗？","reply":"同步进日历"}\n```')
    elif "MIDSTREAM_FAIL" in text:
        emit_chunk(sid, "第一条气泡先正常流式落地，接着模拟上游报错。\n\n")
        emit_chunk(sid, "第二段写到一半的时候上游突然中断")
        time.sleep(0.25)
        emit({"jsonrpc": "2.0", "id": rid, "error": {"code": -32000, "message": "simulated upstream disconnect"}})
        return
    elif "MIDSTREAM_CANCEL" in text:
        emit_chunk(sid, "第一条气泡先发出来，等用户点停止按钮取消。\n\n")
        emit_chunk(sid, "第二条气泡正在慢慢生成中，马上检查是否已取消……")
        for _ in range(80):
            if sid in cancelled:
                cancelled.discard(sid)
                emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "cancelled"}})
                return
            time.sleep(0.03)
        emit_chunk(sid, "\n\n如果没取消才会看到这句。")
    elif "BARGE_IN_TEST" in text:
        emit_chunk(sid, "第一条气泡先发出来，马上测试中途插话打断。\n\n")
        emit_chunk(sid, "第二条气泡应该在停顿期被主人新消息直接取消。\n\n")
        emit_chunk(sid, "第三条气泡也不应该落进历史。")
    elif "BARGE_IN_FOLLOWUP" in text:
        saw_notice = "其余 2 条已因主人插话取消" in raw_text or "已因主人插话取消" in raw_text
        tag = "NOTICE_OK" if saw_notice else "NOTICE_MISSING"
        emit_chunk(sid, f"收到你的插话啦！旧队列已丢弃（{tag}），直接按新问题回你。")
    elif "EXPLICIT_MIXED_DELIVERABLE" in text:
        emit_chunk(sid, "刚把 6 个 GitHub 仓库翻了个底朝天，最硬核的是二进制逆向出来的那批隐藏规则。<message_")
        time.sleep(0.03)
        emit_chunk(sid, "break/>附件：[拆解报告](<demo_report.md>)<message_break/>")
        time.sleep(0.03)
        emit_chunk(sid, '```momo-choices\n{"kind":"decision","title":"要继续推进 M1 吗？","reply":"推进 M1"}\n```')
    elif "TOOL_RECOVER_TEST" in text:
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "tc-inspect-1",
                    "name": "momo_manage_worker",
                    "status": "in_progress",
                },
            },
        })
        time.sleep(0.02)
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": "tc-inspect-1",
                    "name": "momo_manage_worker",
                    "status": "completed",
                },
            },
        })
        emit_chunk(sid, "刚帮你查完进度啦，后台那单正在跑第 3 步。<message_break/>")
        emit_chunk(sid, "要不要我继续帮你盯着，跑完立刻告诉你？")
    elif "DISABLED_TAG_LEAK_CHECK" in text:
        emit_chunk(sid, "先说结论。<message_break/>再补一句细节，顺便提下代码里的 `<message_break/>` 标签。")
    elif "WORKER_SEGMENTED_TASK" in raw_text:
        emit_chunk(
            sid,
            "刚帮你把后台核查跑完啦，全部指标都对上了。<message_break/>"
            "附件：[核查报告](<worker_report.md>)<message_break/>"
            '```momo-choices\n{"kind":"decision","title":"要合进 main 吗？","reply":"合进 main"}\n```',
        )
    else:
        emit_chunk(sid, "收到啦。")

    emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    msg = json.loads(line)
    method = msg.get("method")
    rid = msg.get("id")
    params = msg.get("params") or {}
    if method == "initialize":
        emit({"jsonrpc": "2.0", "id": rid, "result": {"protocolVersion": 1, "agentInfo": {"name": "fake-seg", "version": "1.0"}}})
    elif method == "session/new":
        sid = f"seg-{len(sessions) + 1}"
        sessions[sid] = params
        emit({"jsonrpc": "2.0", "id": rid, "result": {"sessionId": sid, "models": {"currentModelId": "gemini-4-neon-high"}}})
    elif method == "session/set_model":
        emit({"jsonrpc": "2.0", "id": rid, "result": {}})
    elif method == "session/cancel":
        cancelled.add(params.get("sessionId"))
    elif method == "session/close":
        emit({"jsonrpc": "2.0", "id": rid, "result": {}})
    elif method == "session/prompt":
        threading.Thread(target=handle_prompt, args=(rid, params), daemon=True).start()
'''


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


class TestSegmentedReplyUnit(unittest.TestCase):
    def test_config_defaults_clamping_and_precedence(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            data_dir = Path(tmp)
            profile_dir = data_dir / "profile"
            profile_dir.mkdir(parents=True, exist_ok=True)

            # Safe default is opt-in (enabled=False).
            default_cfg = load_segmented_reply_config(data_dir, base_env={}, env={})
            self.assertFalse(default_cfg.enabled)
            self.assertEqual(default_cfg.max_bubbles, 4)
            self.assertEqual(default_cfg.min_total_chars_for_split, 24)

            # profile/config.yaml enables & tunes parameters.
            (profile_dir / "config.yaml").write_text(
                "chat:\n  segmented_reply:\n    enabled: true\n    max_bubbles: 3\n    min_delay_s: 0.8\n",
                encoding="utf-8",
            )
            yaml_cfg = load_segmented_reply_config(data_dir, base_env={}, env={})
            self.assertTrue(yaml_cfg.enabled)
            self.assertEqual(yaml_cfg.max_bubbles, 3)
            self.assertAlmostEqual(yaml_cfg.min_delay_s, 0.8)

            # Explicit base_env=0 overrides both YAML and process env=1.
            disabled_cfg = load_segmented_reply_config(
                data_dir,
                base_env={SEGMENTED_REPLY_ENV: "0"},
                env={SEGMENTED_REPLY_ENV: "1"},
            )
            self.assertFalse(disabled_cfg.enabled)

            # Env overrides clamp extreme values safely.
            clamped = SegmentedReplyConfig.from_env(
                {
                    SEGMENTED_REPLY_ENV: "true",
                    "MOMO_AGY_SEGMENTED_MAX_BUBBLES": "99",
                    "MOMO_AGY_SEGMENTED_MIN_DELAY_S": "3.0",
                    "MOMO_AGY_SEGMENTED_MAX_DELAY_S": "1.0",
                    "MOMO_AGY_SEGMENTED_DELAY_SCALE": "-5",
                }
            )
            self.assertTrue(clamped.enabled)
            self.assertEqual(clamped.max_bubbles, 6)
            self.assertEqual(clamped.min_delay_s, 3.0)
            self.assertEqual(clamped.max_delay_s, 3.0)
            self.assertEqual(clamped.delay_scale, 0.0)

    def test_short_single_beat_and_greeting_not_forced_split(self) -> None:
        text = "在的在的～刚忙完，找我有啥事呀？"
        self.assertEqual(split_into_bubbles(text), [text])
        short_two_line = "在的呀～\n\n找我有啥事？"
        self.assertTrue(should_bypass_segmentation(short_two_line))
        self.assertEqual(split_into_bubbles(short_two_line), [short_two_line])

    def test_multi_beat_conversational_splits_cleanly(self) -> None:
        text = (
            "在的在的～刚还在帮你盯编译呢。\n\n"
            "刚才那版三点波动已经严格居中啦，实测偏差 0.00px。\n\n"
            "要不要直接装到本机看看效果？"
        )
        bubbles = split_into_bubbles(text)
        self.assertEqual(len(bubbles), 3)
        self.assertTrue(bubbles[0].startswith("在的在的"))
        self.assertIn("0.00px", bubbles[1])
        self.assertTrue(bubbles[2].endswith("？"))

    def test_explicit_bubble_delimiter_supported(self) -> None:
        text = "好嘞！<|bubble|>我这就去核实一下，马上告诉你结果。<|bubble|>顺便帮你把明天的日历也看一眼。"
        bubbles = split_into_bubbles(text)
        self.assertEqual(len(bubbles), 3)
        self.assertEqual(bubbles[0], "好嘞！")

    def test_explicit_message_break_unlocks_mixed_prose_attachment_and_choices_cards(self) -> None:
        text = (
            "刚把 6 个 GitHub 仓库翻了个底朝天，最硬核的是二进制逆向出来的那批隐藏规则。"
            "<message_break/>"
            "附件：[拆解报告](<report.md>)"
            "<message_break/>"
            '```momo-choices\n{"kind":"decision","title":"推进 M1？","reply":"推进 M1"}\n```'
        )
        self.assertTrue(has_explicit_break(text))
        self.assertFalse(should_bypass_segmentation(text))
        bubbles = split_into_bubbles(text)
        self.assertEqual(len(bubbles), 3)
        self.assertTrue(bubbles[0].startswith("刚把 6 个"))
        self.assertEqual(bubbles[1], "附件：[拆解报告](<report.md>)")
        self.assertTrue(bubbles[2].startswith("```momo-choices"))
        for b in bubbles:
            self.assertNotIn("<message_break", b)

    def test_explicit_message_break_preserves_intra_bubble_newlines_and_code_blocks(self) -> None:
        text = (
            "第一泡第一段。\n\n第一泡第二段，代码里写 `<message_break/>` 不会被误切。"
            "<message_break />"
            "```html\n<message_break/>\n```\n\n这段代码块里的标签也必须原样保留。"
        )
        bubbles = split_into_bubbles(text)
        self.assertEqual(len(bubbles), 2)
        self.assertIn("\n\n第一泡第二段", bubbles[0])
        self.assertIn("`<message_break/>`", bubbles[0])
        self.assertIn("```html\n<message_break/>\n```", bubbles[1])

    def test_disabled_or_capped_segmentation_strips_outside_tags_without_leaking(self) -> None:
        raw = "<message_break/>第一句。<message_break/><message_break/>第二句，但 `<message_break/>` 保留。<message_break/>"
        disabled = SegmentedReplyConfig(enabled=False)
        out_disabled = split_into_bubbles(raw, disabled)
        self.assertEqual(out_disabled, ["第一句。\n\n第二句，但 `<message_break/>` 保留。"])

        capped = SegmentedReplyConfig(enabled=True, max_bubbles=1)
        out_capped = split_into_bubbles(raw, capped)
        self.assertEqual(out_capped, ["第一句。\n\n第二句，但 `<message_break/>` 保留。"])

        self.assertEqual(
            sanitize_message_breaks("```xml\n<message_break/>\n```<message_break/>正文"),
            "```xml\n<message_break/>\n```\n\n正文",
        )

    def test_explicit_lead_in_colon_merges_forward_into_list_or_attachment(self) -> None:
        list_case = "主要有两个结论：<message_break/>- 第一条结论\n- 第二条结论"
        self.assertEqual(split_into_bubbles(list_case), ["主要有两个结论：\n\n- 第一条结论\n- 第二条结论"])

        att_case = "报告如下：<message_break/>附件：[下载 PDF](<report.pdf>)"
        self.assertEqual(split_into_bubbles(att_case), ["报告如下：\n\n附件：[下载 PDF](<report.pdf>)"])

    def test_streaming_chunker_explicit_partial_tag_and_upgrade_from_fallback_bypass(self) -> None:
        # Chunk 1 contains a URL (triggers fallback bypass), then `<message_break/>` arrives split across chunks.
        chunker = StreamingBubbleChunker(SegmentedReplyConfig(max_bubbles=4))
        self.assertEqual(chunker.feed("PR 已经更新在 https://github.com/Miri-Labs/MoMo-Agent/pull/453 。"), [])
        self.assertTrue(chunker.bypassed)
        self.assertEqual(chunker.feed("<message_"), [])
        self.assertEqual(chunker.feed("break/>"), [])
        emitted = chunker.feed("附件：[预览](<card.html>)")
        self.assertTrue(chunker.explicit_mode)
        self.assertFalse(chunker.bypassed)
        self.assertEqual(emitted, ["PR 已经更新在 https://github.com/Miri-Labs/MoMo-Agent/pull/453 。"])
        tail = chunker.finish()
        self.assertEqual(tail, ["附件：[预览](<card.html>)"])

    def test_streaming_chunker_tool_call_pause_and_post_tool_recovery(self) -> None:
        chunker = StreamingBubbleChunker(SegmentedReplyConfig(max_bubbles=4))
        self.assertEqual(chunker.feed("我先查一下"), [])
        chunker.begin_tool_call()
        chunker.end_tool_call()
        emitted = chunker.feed("查完啦，后台任务一切正常。<message_break/>要继续盯着吗？")
        self.assertEqual(emitted, ["查完啦，后台任务一切正常。"])
        self.assertEqual(chunker.finish(), ["要继续盯着吗？"])

    def test_delay_curve_deducts_elapsed_generation_time(self) -> None:
        cfg = SegmentedReplyConfig(min_delay_s=0.70, max_delay_s=1.55, jitter_s=0.0)
        base = compute_bubble_delay("这是一段用于测试耗时扣除的中等长度气泡文本。", 1, cfg)
        deducted = compute_bubble_delay("这是一段用于测试耗时扣除的中等长度气泡文本。", 1, cfg, elapsed_s=0.4)
        self.assertAlmostEqual(deducted, max(0.0, base - 0.4), places=5)
        self.assertEqual(compute_bubble_delay("任意气泡", 1, cfg, elapsed_s=5.0), 0.0)
        self.assertEqual(compute_bubble_delay("首泡永远零假延", 0, cfg, elapsed_s=0.0), 0.0)

    def test_anti_ai_prompt_rules_in_communication_and_segmented_hint(self) -> None:
        comm = MOMO_PROMPT_CONFIG["communication"]
        self.assertIn("日常闲聊默认不加粗", comm)
        self.assertIn("禁用 `#` 多级标题", comm)
        self.assertIn("严禁留悬空冒号", comm)
        self.assertIn("避免电报体碎片", comm)
        self.assertIn("我已经处理完啦", comm)
        self.assertIn("绝不在 `options` 数组里额外塞冗余的“不用了/取消”", comm)
        self.assertIn("<message_break/>", SEGMENTED_REPLY_PROMPT_HINT)
        self.assertIn("禁止把引子句与紧随其后的 Markdown 列表拆开", SEGMENTED_REPLY_PROMPT_HINT)
        self.assertIn("默认不加粗", SEGMENTED_REPLY_PROMPT_HINT)

    def test_structured_markdown_links_attachments_and_cards_bypass_segmentation(self) -> None:
        samples = [
            "给你看下实现：\n\n```python\nprint('hi')\n```\n\n直接跑就行。",
            "主要有两个原因：\n\n- 第一个原因说明一下\n- 第二个原因说明一下",
            "主要有两步：\n\n1. 先检查日志状态\n2. 再跑全量回归测试",
            "主要有两点：\n\n1、先补齐配置开关\n2、再补全边界保护测试",
            "参数对比如下：\n\n| 参数 | 默认值 |\n|---|---|\n| max_bubbles | 4 |",
            "### 总结\n\n第一段说明在这里。\n\n第二段说明在这里。",
            "参考原话如下：\n\n> 这条先别合并，提 PR 一起打磨。",
            "公式如下：\n\n$$d = 0.35 + 0.34 \\ln(n + 1)$$\n\n这样长短句都自然。",
            '要不要推进？\n\n```momo-choices\n{"kind":"decision","title":"推进？","reply":"推进"}\n```',
            "报告已经整理好了，你可以直接点开看。\n\n附件：[下载 PDF](<report.pdf>)",
            "PR 已经建好啦，你可以先预览一下改动细节。\n\n链接在这：https://github.com/Miri-Labs/MoMo-Agent/pull/453",
            "刚才这段在录音里提过，可以回听原音。\n\n[21:06 原音](momoagent://source/abc/def)",
        ]
        for sample in samples:
            self.assertTrue(should_bypass_segmentation(sample), f"Expected bypass for: {sample!r}")
            self.assertEqual(split_into_bubbles(sample), [sample], f"Must stay 1 bubble: {sample!r}")

    def test_lead_in_colon_merges_forward_into_following_paragraph(self) -> None:
        text = "先说结论：\n\n刚才把分段停顿和防强拆阈值都调顺了，手感比之前轻巧不少。\n\n你待会儿可以直接上手试两句。"
        bubbles = split_into_bubbles(text)
        self.assertEqual(len(bubbles), 2)
        self.assertTrue(bubbles[0].startswith("先说结论："))
        self.assertIn("防强拆阈值", bubbles[0])

    def test_max_bubbles_caps_and_merges_tiny_fragments(self) -> None:
        cfg = SegmentedReplyConfig(max_bubbles=3, min_bubble_chars=10)
        text = "第一段开场话术。\n\n嗯。\n\n第二段正式核心结论在这里。\n\n第三段补充细节在这里。\n\n第四段尾巴收口在这里。"
        bubbles = split_into_bubbles(text, cfg)
        self.assertEqual(len(bubbles), 3)
        self.assertIn("嗯。", bubbles[0])
        self.assertIn("第四段尾巴收口", bubbles[-1])

    def test_streaming_chunker_emits_bubble_one_before_finish(self) -> None:
        chunker = StreamingBubbleChunker(SegmentedReplyConfig(max_bubbles=4, lookahead_chars=6))
        self.assertEqual(chunker.feed("在的呀～刚还在忙呢。"), [])
        # Blank line alone waits for lookahead so structured blocks cannot slip past.
        self.assertEqual(chunker.feed("\n\n"), [])
        emitted = chunker.feed("第二段正在流式生成中，马上就快好")
        self.assertEqual(emitted, ["在的呀～刚还在忙呢。"])
        self.assertEqual(chunker.emitted_count, 1)
        emitted2 = chunker.feed("啦。\n\n第三段收尾问句在这里？")
        self.assertEqual(emitted2, ["第二段正在流式生成中，马上就快好啦。"])
        tail = chunker.finish()
        self.assertEqual(tail, ["第三段收尾问句在这里？"])

    def test_streaming_lookahead_protects_code_list_and_choice_card_after_intro(self) -> None:
        cases = [
            ("已经帮你写好了，看看这段代码。\n\n", "```python\ndef fib(n):\n    return n\n```"),
            ("总结下来主要是两件事。\n\n", "- 第一件事要补测试\n- 第二件事要查 CI"),
            ("明天下午五点是空着的，可以直接排上。\n\n", '```momo-choices\n{"kind":"decision","title":"加入日历？","reply":"加入"}\n```'),
            ("文档已经导出放到工作区里了。\n\n", "附件：[下载报告](<summary.md>)"),
            ("改动已经推送到远端分支了。\n\n", "https://github.com/Miri-Labs/MoMo-Agent/pull/999"),
        ]
        for intro, structured in cases:
            chunker = StreamingBubbleChunker(SegmentedReplyConfig(max_bubbles=4))
            self.assertEqual(chunker.feed(intro), [], f"Intro must hold for lookahead: {intro!r}")
            self.assertEqual(chunker.feed(structured), [], f"Structured tail must bypass: {structured!r}")
            self.assertTrue(chunker.bypassed)
            final = chunker.finish()
            self.assertEqual(len(final), 1)
            self.assertIn(intro.strip(), final[0])
            self.assertIn(structured.strip(), final[0])

    def test_late_choice_card_after_bubble_one_stays_glued_to_bubble_two(self) -> None:
        chunker = StreamingBubbleChunker(SegmentedReplyConfig(max_bubbles=4))
        self.assertEqual(chunker.feed("刚帮你核对完明天的安排啦，整体挺宽裕的。\n\n"), [])
        b1 = chunker.feed("明天下午五点目前空着，没有冲突，要不要我顺手同步进日历？\n\n")
        self.assertEqual(b1, ["刚帮你核对完明天的安排啦，整体挺宽裕的。"])
        # Now a choice card arrives late: must NOT split "明天下午五点..." away from the card!
        self.assertEqual(
            chunker.feed('```momo-choices\n{"kind":"decision","title":"同步进日历？","reply":"同步"}\n```'),
            [],
        )
        tail = chunker.finish()
        self.assertEqual(len(tail), 1)
        self.assertIn("明天下午五点目前空着", tail[0])
        self.assertIn("```momo-choices", tail[0])

    def test_streaming_chunker_suppresses_on_tool_activity(self) -> None:
        chunker = StreamingBubbleChunker()
        chunker.suppress()
        self.assertEqual(chunker.feed("第一段开场话术在这里。\n\n第二段正式内容在这里。"), [])
        self.assertEqual(chunker.finish(), [])

    def test_streaming_unclosed_inline_code_with_break_tag_never_splits_prematurely(self) -> None:
        # Case 1: inline code span containing `<message_break/>` followed by more tokens in the same chunk.
        c1 = StreamingBubbleChunker(SegmentedReplyConfig(max_bubbles=4))
        self.assertEqual(c1.feed("刚才提到 `<message_break/> hello"), [])
        self.assertFalse(c1.explicit_mode)
        self.assertEqual(c1.feed(" world` 才是真正的代码。"), [])
        self.assertFalse(c1.explicit_mode)
        self.assertEqual(c1.finish(), ["刚才提到 `<message_break/> hello world` 才是真正的代码。"])

        # Case 2: tag right at chunk boundary before closing backtick arrives.
        c2 = StreamingBubbleChunker(SegmentedReplyConfig(max_bubbles=4))
        self.assertEqual(c2.feed("你可以写 `<message_break/>"), [])
        self.assertFalse(c2.explicit_mode)
        self.assertEqual(c2.feed("` 来换泡。"), [])
        self.assertFalse(c2.explicit_mode)
        self.assertEqual(c2.finish(), ["你可以写 `<message_break/>` 来换泡。"])

        # Case 3: inline code span closes cleanly, followed by a real explicit `<message_break/>`.
        c3 = StreamingBubbleChunker(SegmentedReplyConfig(max_bubbles=4))
        self.assertEqual(c3.feed("协议用 `<message_break/>"), [])
        self.assertEqual(c3.feed("` 分泡。<message_break/>下一泡在这。"), ["协议用 `<message_break/>` 分泡。"])
        self.assertTrue(c3.explicit_mode)
        self.assertEqual(c3.finish(), ["下一泡在这。"])

    def test_delay_curve_zero_for_first_bounded_for_rest(self) -> None:
        cfg = SegmentedReplyConfig(min_delay_s=0.70, max_delay_s=1.55, jitter_s=0.22)
        self.assertEqual(compute_bubble_delay("任何文字", 0, cfg), 0.0)
        rng = random.Random(42)
        short_d = compute_bubble_delay("好嘞～", 1, cfg, rng=rng)
        long_d = compute_bubble_delay("这是一段稍微长一点的正常聊天回复，需要停顿更自然一些。", 2, cfg, rng=rng)
        self.assertGreaterEqual(short_d, 0.55)
        self.assertLessEqual(short_d, 1.70)
        self.assertGreater(long_d, short_d - 0.2)

    def test_stitch_assistant_turns_merges_same_run_id_only(self) -> None:
        rows = [
            {"role": "user", "run_id": "r1", "content": "嗨？"},
            {"role": "assistant", "run_id": "r1", "content": "在的在的～"},
            {"role": "assistant", "run_id": "r1", "content": "刚改完气泡脊柱。"},
            {"role": "assistant", "run_id": "r1", "content": "要试试吗？"},
            {"role": "user", "run_id": "r2", "content": "要！"},
            {"role": "assistant", "run_id": "", "content": "主动推送 1"},
            {"role": "assistant", "run_id": "", "content": "主动推送 2"},
        ]
        stitched = stitch_assistant_turns(rows)
        self.assertEqual(len(stitched), 5)
        self.assertEqual(stitched[1]["content"], "在的在的～\n\n刚改完气泡脊柱。\n\n要试试吗？")
        self.assertEqual(stitched[3]["content"], "主动推送 1")
        self.assertEqual(stitched[4]["content"], "主动推送 2")


class TestAgyGatewaySegmentedIntegration(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp_dir = Path(self._tmp.name)
        self.data_dir = self.tmp_dir / "data"
        port = _free_port()
        momo_agent.initialize(self.data_dir, port)
        self.conn = json.loads((self.data_dir / "connection.json").read_text(encoding="utf-8"))
        self.api_key = (self.data_dir / "api-key").read_text(encoding="utf-8").strip()
        self.fake_script = self.tmp_dir / "fake_seg_acp.py"
        self.fake_script.write_text(SEGMENTED_FAKE_ACP_SERVER, encoding="utf-8")
        self.headers = {"Authorization": f"Bearer {self.api_key}"}
        self.gateway = AgyGateway(
            self.data_dir,
            self.conn,
            python_executable=Path(sys.executable),
            base_env=dict(os.environ),
            client_factory=lambda cwd: AgyAcpClient(
                cwd=cwd,
                cmd_override=[sys.executable, "-u", str(self.fake_script)],
                env=dict(os.environ),
            ),
            segmented_reply=True,
            segmented_reply_config=SegmentedReplyConfig(
                enabled=True,
                min_delay_s=0.18,
                max_delay_s=0.32,
                jitter_s=0.0,
                delay_scale=1.0,
                poll_interval_s=0.02,
            ),
        )
        self.app = self.gateway.create_app()
        self.server = TestServer(self.app)
        self.client = TestClient(self.server)
        await self.client.start_server()
        self.gateway.port = self.server.port

    async def asyncTearDown(self) -> None:
        await self.client.close()
        self.gateway._close_acp_resources()
        self.gateway.bridge.db.close()
        self.gateway.store.db.close()
        self._tmp.cleanup()

    async def _send_chat(self, text: str) -> str:
        resp = await self.client.post(
            "/momo/v1/conversation/messages",
            headers=self.headers,
            json={"content": text, "operation_id": str(uuid.uuid4())},
        )
        self.assertIn(resp.status, (200, 201, 202), await resp.text())
        data = await resp.json()
        return str(data.get("run_id") or data.get("run", {}).get("run_id") or "")

    async def _wait_run_settled(self, run_id: str, timeout: float = 8.0) -> str:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            row = self.gateway.bridge.db.execute("SELECT status FROM chat_runs WHERE run_id=?", (run_id,)).fetchone()
            if row and row["status"] in ("completed", "failed", "cancelled"):
                return str(row["status"])
            await asyncio.sleep(0.03)
        raise AssertionError(f"run {run_id} did not settle within {timeout}s")

    async def test_opt_in_default_disabled_does_not_inject_prompt_hint(self) -> None:
        clean_env = {k: v for k, v in os.environ.items() if not k.startswith("MOMO_AGY_SEGMENTED")}
        gw = AgyGateway(
            self.data_dir,
            self.conn,
            python_executable=Path(sys.executable),
            base_env=clean_env,
            manage_acp=False,
        )
        try:
            self.assertFalse(gw._segmented_reply_enabled)
            prompt = gw._build_main_chat_system_prompt(memory_snapshot="", chat_mode="standard")
            self.assertNotIn(SEGMENTED_REPLY_PROMPT_HINT, prompt)
        finally:
            gw.bridge.db.close()
            gw.store.db.close()

    async def test_multi_bubble_stream_wait_reason_single_push_and_history_stitch(self) -> None:
        push_calls: list[tuple[str, str]] = []
        orig_emit = self.gateway.push.emit

        def _spy_emit(key, kind, **kwargs):
            push_calls.append((str(key), str(kind)))
            return orig_emit(key, kind, **kwargs)

        self.gateway.push.emit = _spy_emit

        run_id = await self._send_chat("MULTI_STREAM 测试分段")
        # Observe intermediate state while run is still active:
        # Bubble 1 committed AND wait_reason == "segmented_reply" so native clients keep 3-dot wave lit!
        saw_intermediate_pacing = False
        deadline = time.monotonic() + 4.0
        while time.monotonic() < deadline:
            rows = self.gateway.store.db.execute(
                "SELECT content FROM messages WHERE run_id=? AND role='assistant' ORDER BY seq",
                (run_id,),
            ).fetchall()
            run_row = self.gateway.bridge.db.execute(
                "SELECT status, wait_reason FROM chat_runs WHERE run_id=?",
                (run_id,),
            ).fetchone()
            if (
                len(rows) >= 1
                and run_row
                and run_row["status"] == "started"
                and run_row["wait_reason"] == SEGMENTED_REPLY_WAIT_REASON
            ):
                saw_intermediate_pacing = True
                break
            if run_row and run_row["status"] == "completed":
                break
            await asyncio.sleep(0.02)

        status = await self._wait_run_settled(run_id)
        self.assertEqual(status, "completed")
        self.assertTrue(
            saw_intermediate_pacing,
            "Expected Bubble 1 to commit while run is active with wait_reason='segmented_reply'",
        )

        final_run = self.gateway.bridge.db.execute(
            "SELECT status, wait_reason FROM chat_runs WHERE run_id=?",
            (run_id,),
        ).fetchone()
        self.assertIsNone(final_run["wait_reason"])

        rows = self.gateway.store.db.execute(
            "SELECT id, content, notification_kind FROM messages WHERE run_id=? AND role='assistant' ORDER BY seq",
            (run_id,),
        ).fetchall()
        self.assertEqual(len(rows), 3)
        self.assertTrue(rows[0]["content"].startswith("在的呀～"))
        self.assertIn("三点波动", rows[1]["content"])
        self.assertIn("手感还自然吗", rows[2]["content"])
        self.assertEqual([r["notification_kind"] for r in rows], ["progress", "progress", "result"])

        # Event-log replay parity: conversation_events must reflect the promoted notification_kind='result' on the final bubble.
        event_kinds = [
            ev["message"].get("notification_kind")
            for ev in self.gateway.store.events.after(0)
            if ev["kind"] == "message.created" and ev["message"].get("run_id") == run_id and ev["message"].get("role") == "assistant"
        ]
        self.assertEqual(event_kinds, ["progress", "progress", "result"])

        # Mobile push must fire ONLY once (final bubble), not 3 times!
        self.assertEqual(len(push_calls), 1, f"Expected 1 push, got {push_calls}")

        # LLM history excerpt stitches all 3 assistant bubbles of the same run_id into 1 Momo turn.
        excerpt = self.gateway._recent_conversation_excerpt(limit=6)
        self.assertEqual(excerpt.count("[Momo]"), 1)
        self.assertIn("在的呀～", excerpt)
        self.assertIn("手感还自然吗", excerpt)

    async def test_short_greeting_code_and_choices_stay_single_bubble(self) -> None:
        for prompt, expected_snippet in (
            ("SHORT_SINGLE", "在的在的"),
            ("SHORT_TWO_LINE_GREETING", "找我有啥事"),
            ("CODE_BYPASS", "```python"),
            ("CHOICES_BYPASS", "```momo-choices"),
        ):
            rid = await self._send_chat(prompt)
            self.assertEqual(await self._wait_run_settled(rid), "completed")
            rows = self.gateway.store.db.execute(
                "SELECT content FROM messages WHERE run_id=? AND role='assistant'",
                (rid,),
            ).fetchall()
            self.assertEqual(len(rows), 1, f"{prompt} should stay 1 bubble, got {[r['content'] for r in rows]}")
            self.assertIn(expected_snippet, rows[0]["content"])

    async def test_barge_in_cancels_remaining_bubbles_suppresses_push_and_notifies_next_turn(self) -> None:
        push_calls: list[str] = []
        orig_emit = self.gateway.push.emit

        def _spy_emit(key, kind, **kwargs):
            push_calls.append(str(kwargs.get("run_id") or ""))
            return orig_emit(key, kind, **kwargs)

        self.gateway.push.emit = _spy_emit
        self.gateway._segmented_reply_config = SegmentedReplyConfig(
            enabled=True,
            min_delay_s=0.9,
            max_delay_s=1.0,
            jitter_s=0.0,
            delay_scale=1.0,
            poll_interval_s=0.02,
        )
        run1 = await self._send_chat("BARGE_IN_TEST")
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            rows = self.gateway.store.db.execute(
                "SELECT content FROM messages WHERE run_id=? AND role='assistant'", (run1,)
            ).fetchall()
            if len(rows) >= 1:
                break
            await asyncio.sleep(0.02)
        self.assertEqual(len(rows), 1)

        # User interrupts mid-pause with a new message!
        run2 = await self._send_chat("BARGE_IN_FOLLOWUP")
        self.assertEqual(await self._wait_run_settled(run1), "completed")
        self.assertEqual(await self._wait_run_settled(run2), "completed")

        run1_meta = self.gateway.bridge.db.execute(
            "SELECT status, wait_reason FROM chat_runs WHERE run_id=?",
            (run1,),
        ).fetchone()
        self.assertIsNone(run1_meta["wait_reason"])

        run1_rows = self.gateway.store.db.execute(
            "SELECT content FROM messages WHERE run_id=? AND role='assistant' ORDER BY seq", (run1,)
        ).fetchall()
        self.assertEqual(len(run1_rows), 1, f"Unsent bubbles leaked into history: {[r['content'] for r in run1_rows]}")
        self.assertIn("第一条气泡", run1_rows[0]["content"])

        # Interrupted run1 must NOT trigger a redundant mobile push; only run2 fires a push.
        self.assertEqual(push_calls, [run2], f"Expected push only for run2, got {push_calls}")

        run2_rows = self.gateway.store.db.execute(
            "SELECT content FROM messages WHERE run_id=? AND role='assistant' ORDER BY seq", (run2,)
        ).fetchall()
        self.assertEqual(len(run2_rows), 1)
        self.assertIn("NOTICE_OK", run2_rows[0]["content"])

    async def test_midstream_failure_after_bubble_one_marks_run_failed_without_fake_push(self) -> None:
        push_calls: list[str] = []
        orig_emit = self.gateway.push.emit

        def _spy_emit(key, kind, **kwargs):
            push_calls.append(str(key))
            return orig_emit(key, kind, **kwargs)

        self.gateway.push.emit = _spy_emit

        run_id = await self._send_chat("MIDSTREAM_FAIL")
        status = await self._wait_run_settled(run_id)
        self.assertEqual(status, "failed", "Mid-stream upstream failure must settle run as failed, not completed")

        run_row = self.gateway.bridge.db.execute(
            "SELECT status, wait_reason, error FROM chat_runs WHERE run_id=?",
            (run_id,),
        ).fetchone()
        self.assertEqual(run_row["status"], "failed")
        self.assertIsNone(run_row["wait_reason"])
        self.assertTrue(bool(run_row["error"]))
        self.assertEqual(push_calls, [], f"Failed mid-stream turn must not emit a completion push: {push_calls}")

    async def test_explicit_cancel_after_bubble_one_marks_run_cancelled_without_push(self) -> None:
        push_calls: list[str] = []
        orig_emit = self.gateway.push.emit

        def _spy_emit(key, kind, **kwargs):
            push_calls.append(str(key))
            return orig_emit(key, kind, **kwargs)

        self.gateway.push.emit = _spy_emit

        run_id = await self._send_chat("MIDSTREAM_CANCEL")
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            rows = self.gateway.store.db.execute(
                "SELECT content FROM messages WHERE run_id=? AND role='assistant'", (run_id,)
            ).fetchall()
            if len(rows) >= 1:
                break
            await asyncio.sleep(0.02)
        self.assertEqual(len(rows), 1)

        # Explicitly cancel the active run (as if user clicked Stop).
        stop_ev = self.gateway._active_stops.get(run_id)
        self.assertIsNotNone(stop_ev)
        stop_ev.set()
        with self.gateway.bridge.db:
            self.gateway.bridge.db.execute(
                "UPDATE chat_runs SET cancel_requested=1 WHERE run_id=?",
                (run_id,),
            )

        status = await self._wait_run_settled(run_id)
        self.assertEqual(status, "cancelled")
        run_row = self.gateway.bridge.db.execute(
            "SELECT status, wait_reason FROM chat_runs WHERE run_id=?",
            (run_id,),
        ).fetchone()
        self.assertIsNone(run_row["wait_reason"])
        self.assertEqual(push_calls, [], f"Cancelled turn must not emit a completion push: {push_calls}")

    async def test_explicit_message_break_mixed_prose_attachment_and_choices_streaming_e2e(self) -> None:
        workspace = self.data_dir / "workspace"
        workspace.mkdir(parents=True, exist_ok=True)
        (workspace / "demo_report.md").write_text("# 拆解报告\n\n核验内容完整。", encoding="utf-8")

        push_calls: list[str] = []
        orig_emit = self.gateway.push.emit

        def _spy_emit(key, kind, **kwargs):
            push_calls.append(str(key))
            return orig_emit(key, kind, **kwargs)

        self.gateway.push.emit = _spy_emit

        run_id = await self._send_chat("EXPLICIT_MIXED_DELIVERABLE")
        self.assertEqual(await self._wait_run_settled(run_id), "completed")

        rows = self.gateway.store.db.execute(
            "SELECT content, attachments_json FROM messages WHERE run_id=? AND role='assistant' ORDER BY seq",
            (run_id,),
        ).fetchall()
        self.assertEqual(len(rows), 3, f"Expected 3 explicit bubbles, got {[r['content'] for r in rows]}")
        self.assertIn("二进制逆向", rows[0]["content"])
        self.assertNotIn("<message_break", rows[0]["content"])
        att_list = json.loads(rows[1]["attachments_json"] or "[]")
        self.assertEqual(len(att_list), 1)
        self.assertEqual(att_list[0]["name"], "demo_report.md")
        self.assertIn("```momo-choices", rows[2]["content"])
        for row in rows:
            self.assertNotIn("<message_break", row["content"])
        self.assertEqual(len(push_calls), 1, f"Expected 1 push across 3 explicit bubbles, got {push_calls}")

    async def test_tool_call_recovery_resumes_segmented_reply_after_non_dispatch_tool(self) -> None:
        push_calls: list[str] = []
        orig_emit = self.gateway.push.emit

        def _spy_emit(key, kind, **kwargs):
            push_calls.append(str(key))
            return orig_emit(key, kind, **kwargs)

        self.gateway.push.emit = _spy_emit

        run_id = await self._send_chat("TOOL_RECOVER_TEST")
        self.assertEqual(await self._wait_run_settled(run_id), "completed")

        rows = self.gateway.store.db.execute(
            "SELECT content FROM messages WHERE run_id=? AND role='assistant' ORDER BY seq",
            (run_id,),
        ).fetchall()
        self.assertEqual(len(rows), 2, f"Expected 2 bubbles after tool recovery, got {[r['content'] for r in rows]}")
        self.assertIn("正在跑第 3 步", rows[0]["content"])
        self.assertIn("继续帮你盯着", rows[1]["content"])
        self.assertEqual(len(push_calls), 1)

    async def test_main_session_lock_released_during_pacing_for_fast_barge_in(self) -> None:
        self.gateway._segmented_reply_config = SegmentedReplyConfig(
            enabled=True,
            min_delay_s=1.8,
            max_delay_s=2.0,
            jitter_s=0.0,
            delay_scale=1.0,
            poll_interval_s=0.04,
        )
        run1 = await self._send_chat("BARGE_IN_TEST")
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            rows = self.gateway.store.db.execute(
                "SELECT content FROM messages WHERE run_id=? AND role='assistant'",
                (run1,),
            ).fetchall()
            if len(rows) >= 1 and not self.gateway._main_session_lock.locked():
                break
            await asyncio.sleep(0.01)

        self.assertFalse(
            self.gateway._main_session_lock.locked(),
            "Main session lock must be released during outbound bubble pacing so barge-in runs immediately",
        )
        t0 = time.monotonic()
        run2 = await self._send_chat("BARGE_IN_FOLLOWUP")
        self.assertEqual(await self._wait_run_settled(run2), "completed")
        elapsed = time.monotonic() - t0
        self.assertLess(elapsed, 1.0, f"Barge-in follow-up took too long ({elapsed:.2f}s); lock or sleep blocked")
        self.assertEqual(await self._wait_run_settled(run1), "completed")

        run2_rows = self.gateway.store.db.execute(
            "SELECT content FROM messages WHERE run_id=? AND role='assistant' ORDER BY seq",
            (run2,),
        ).fetchall()
        self.assertEqual(len(run2_rows), 1)
        self.assertIn("NOTICE_OK", run2_rows[0]["content"])

    async def test_disabled_gateway_strips_raw_message_break_tags(self) -> None:
        self.gateway._segmented_reply_enabled = False
        self.gateway._segmented_reply_config = SegmentedReplyConfig(enabled=False)
        run_id = await self._send_chat("DISABLED_TAG_LEAK_CHECK")
        self.assertEqual(await self._wait_run_settled(run_id), "completed")

        rows = self.gateway.store.db.execute(
            "SELECT content FROM messages WHERE run_id=? AND role='assistant' ORDER BY seq",
            (run_id,),
        ).fetchall()
        self.assertEqual(len(rows), 1)
        self.assertIn("先说结论。", rows[0]["content"])
        self.assertIn("`<message_break/>`", rows[0]["content"])
        # Ensure outside-code tag was stripped cleanly.
        self.assertNotIn("先说结论。<message_break/>", rows[0]["content"])

    async def test_background_worker_and_proactive_segmented_delivery_single_push_and_unseen_stitch(self) -> None:
        push_calls: list[tuple[str, str]] = []
        orig_emit = self.gateway.push.emit

        def _spy_emit(key, kind, **kwargs):
            push_calls.append((str(key), str(kwargs.get("run_id") or "")))
            return orig_emit(key, kind, **kwargs)

        self.gateway.push.emit = _spy_emit

        # 1. Explicit background Chat Worker segmented delivery (prose + worktree attachment + momo-choices).
        ticket_id = f"agy-chat-{uuid.uuid4().hex[:8]}"
        worktree_dir = self.gateway.dsh_work_dir / ticket_id
        worktree_dir.mkdir(parents=True, exist_ok=True)
        (worktree_dir / "worker_report.md").write_text("# Worker Report\n\nAll green.", encoding="utf-8")

        run_id = f"run_worker_{uuid.uuid4().hex[:8]}"
        msg_id = f"msg-{uuid.uuid4().hex[:8]}"
        thread_id = f"chat:work:{run_id}"
        now = time.time()
        with self.gateway.bridge.db:
            self.gateway.bridge.db.execute(
                """INSERT INTO triggers(
                       id, kind, thread_id, message_id, actor_id, actor_name,
                       addressed, human, observed, text, at_iso, run_id, polled_at
                   ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                (
                    f"momo:{msg_id}",
                    "chat",
                    thread_id,
                    msg_id,
                    "user",
                    "主人",
                    1,
                    1,
                    0,
                    "跑后台核查",
                    "2026-12-23T11:00:00+08:00",
                    run_id,
                    now,
                ),
            )
            self.gateway.bridge.db.execute(
                """INSERT INTO chat_runs(
                       run_id, operation_id, session_id, work_id, title, status,
                       ticket_id, intent, cancellable, trigger_id, created_at, updated_at
                   ) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)""",
                (
                    run_id,
                    None,
                    self.gateway.store.identity["root"],
                    f"work:{run_id}",
                    "后台核查",
                    "started",
                    ticket_id,
                    "new",
                    1,
                    f"momo:{msg_id}",
                    now,
                    now,
                ),
            )
        self.gateway._upsert_ticket(
            {
                "id": ticket_id,
                "title": "后台核查",
                "state": "ended",
                "strength": "explicit",
                "directory": str(worktree_dir),
                "ended": {"outcome": "completed"},
            }
        )

        delivered = await self.gateway._deliver_segmented_reply(
            out_id_prefix=f"agy-out-{run_id}",
            text=(
                "刚帮你把后台核查跑完啦，全部指标都对上了。<message_break/>"
                "附件：[核查报告](<worker_report.md>)<message_break/>"
                '```momo-choices\n{"kind":"decision","title":"要合进 main 吗？","reply":"合进 main"}\n```'
            ),
            ticket_id=ticket_id,
            result_outcome="completed",
            channel={"id": thread_id, "address": {"messageId": msg_id}},
            direct_run_id=run_id,
        )
        self.assertEqual(delivered, 3)

        worker_rows = self.gateway.store.db.execute(
            "SELECT content, attachments_json FROM messages WHERE run_id=? AND role='assistant' ORDER BY seq",
            (run_id,),
        ).fetchall()
        self.assertEqual(len(worker_rows), 3)
        self.assertIn("全部指标都对上了", worker_rows[0]["content"])
        self.assertEqual(json.loads(worker_rows[0]["attachments_json"] or "[]"), [])
        worker_atts = json.loads(worker_rows[1]["attachments_json"] or "[]")
        self.assertEqual(len(worker_atts), 1)
        self.assertEqual(worker_atts[0]["name"], "worker_report.md")
        self.assertIn("```momo-choices", worker_rows[2]["content"])
        self.assertEqual(json.loads(worker_rows[2]["attachments_json"] or "[]"), [])
        worker_run = self.gateway.bridge.db.execute(
            "SELECT status, wait_reason FROM chat_runs WHERE run_id=?",
            (run_id,),
        ).fetchone()
        self.assertEqual(worker_run["status"], "completed")
        self.assertIsNone(worker_run["wait_reason"])
        self.assertEqual(len(push_calls), 1, f"Background worker segmented reply must emit 1 push, got {push_calls}")

        # 1b. Legacy worker (no explicit `附件：` line, file in worktree) attaches worktree file ONCE on final bubble.
        legacy_tid = f"agy-work-{uuid.uuid4().hex[:8]}"
        legacy_wt = self.gateway.dsh_work_dir / legacy_tid
        legacy_wt.mkdir(parents=True, exist_ok=True)
        (legacy_wt / "legacy_preview.html").write_text("<html><body><h1>Preview</h1></body></html>", encoding="utf-8")
        self.gateway._upsert_ticket(
            {
                "id": legacy_tid,
                "title": "旧版工作区产物",
                "state": "ended",
                "strength": "inferred",
                "directory": str(legacy_wt),
                "ended": {"outcome": "completed"},
            }
        )
        legacy_delivered = await self.gateway._deliver_segmented_reply(
            out_id_prefix=f"agy-worker-{legacy_tid}",
            text="页面已经搭好放到工作区啦。<message_break/>你直接点开看看布局合不合适。",
            ticket_id=legacy_tid,
            channel={"id": f"proactive:{legacy_tid}"},
        )
        self.assertEqual(legacy_delivered, 2)
        legacy_rows = self.gateway.store.db.execute(
            "SELECT content, attachments_json FROM messages WHERE run_id=? AND role='assistant' ORDER BY seq",
            (f"run_proactive_{legacy_tid}",),
        ).fetchall()
        self.assertEqual(len(legacy_rows), 2)
        self.assertEqual(json.loads(legacy_rows[0]["attachments_json"] or "[]"), [])
        legacy_atts = json.loads(legacy_rows[1]["attachments_json"] or "[]")
        self.assertEqual(len(legacy_atts), 1)
        self.assertEqual(legacy_atts[0]["name"], "legacy_preview.html")

        # 2. Proactive segmented reply (prose + choices) creates 1 run_id, 1 push, and stitches cleanly in unseen tail.
        proactive_tid = f"agy-work-{uuid.uuid4().hex[:8]}"
        self.gateway._upsert_ticket(
            {
                "id": proactive_tid,
                "title": "会议改期提醒",
                "state": "ended",
                "strength": "inferred",
                "ended": {"outcome": "completed"},
            }
        )
        proactive_delivered = await self.gateway._deliver_segmented_reply(
            out_id_prefix=f"agy-proactive-{proactive_tid}",
            text=(
                "刚看到飞书群把明天 17:00 的评审改到了 18:00，核对了一下你 18:00 是空着的。<message_break/>"
                '```momo-choices\n{"kind":"decision","title":"要顺手改到 18:00 吗？","reply":"改到 18:00"}\n```'
            ),
            ticket_id=proactive_tid,
            channel={"id": f"proactive:{proactive_tid}"},
        )
        self.assertEqual(proactive_delivered, 2)
        proactive_run_id = f"run_proactive_{proactive_tid}"
        proactive_rows = self.gateway.store.db.execute(
            "SELECT content, notification_kind FROM messages WHERE run_id=? AND role='assistant' ORDER BY seq",
            (proactive_run_id,),
        ).fetchall()
        self.assertEqual(len(proactive_rows), 2)
        self.assertEqual(proactive_rows[0]["notification_kind"], "progress")
        self.assertEqual(proactive_rows[1]["notification_kind"], "proactive")
        proactive_run = self.gateway.bridge.db.execute(
            "SELECT status, wait_reason FROM chat_runs WHERE run_id=?",
            (proactive_run_id,),
        ).fetchone()
        self.assertEqual(proactive_run["status"], "completed")
        self.assertIsNone(proactive_run["wait_reason"])
        # Total pushes across worker (3 bubbles) + legacy worker (2 bubbles) + proactive (2 bubbles) = 3 pushes (1 each)!
        self.assertEqual(len(push_calls), 3, f"Expected 1 push per segmented turn, got {push_calls}")

        # `_unseen_assistant_messages_since` stitches each multi-bubble run into ONE `[Momo 后台/主动回复]` entry.
        unseen_text, _ = self.gateway._unseen_assistant_messages_since(0)
        self.assertEqual(unseen_text.count("[Momo 后台/主动回复]"), 3)
        self.assertIn("全部指标都对上了", unseen_text)
        self.assertIn("改到了 18:00", unseen_text)

    async def test_worker_and_proactive_prompts_include_segmented_hint_only_when_enabled(self) -> None:
        pro_off = build_proactive_orchestrator_system_prompt(None, segmented_reply=False)
        pro_on = build_proactive_orchestrator_system_prompt(None, segmented_reply=True)
        self.assertNotIn("<message_break/>", pro_off)
        self.assertIn("<message_break/>", pro_on)

        # Verify AgyWorkerRunner injects SEGMENTED_REPLY_PROMPT_HINT only when segmented_reply=True
        # and strips `<message_break/>` from WorkerResult.summary while keeping reply_text intact for pacing.
        captured_prompts: list[str] = []

        class _CapturingClient(AgyAcpClient):
            def new_session(self, *, cwd=None, system_prompt_append="", model="", mode="", mcp_servers=(), timeout=30.0):
                captured_prompts.append(system_prompt_append)
                return super().new_session(
                    cwd=cwd,
                    system_prompt_append=system_prompt_append,
                    model=model,
                    mode=mode,
                    mcp_servers=mcp_servers,
                    timeout=timeout,
                )

        def _make_cap(cwd: Path) -> AgyAcpClient:
            return _CapturingClient(
                cwd=cwd,
                cmd_override=[sys.executable, "-u", str(self.fake_script)],
                env=dict(os.environ),
            )

        worker_off = AgyWorkerRunner(
            self.data_dir,
            client_factory=_make_cap,
            worktrees_root=self.tmp_dir / "wt-off",
            segmented_reply=False,
        )
        res_off = await asyncio.to_thread(
            worker_off.run_task,
            title="WORKER_SEGMENTED_TASK",
            scope="WORKER_SEGMENTED_TASK",
            is_explicit_chat=True,
        )
        self.assertNotIn(SEGMENTED_REPLY_PROMPT_HINT, captured_prompts[-1])
        self.assertNotIn("<message_break/>", captured_prompts[-1])
        self.assertNotIn("<message_break/>", res_off.summary)
        self.assertIn("<message_break/>", res_off.reply_text)

        worker_on = AgyWorkerRunner(
            self.data_dir,
            client_factory=_make_cap,
            worktrees_root=self.tmp_dir / "wt-on",
            segmented_reply=True,
        )
        res_on = await asyncio.to_thread(
            worker_on.run_task,
            title="WORKER_SEGMENTED_TASK",
            scope="WORKER_SEGMENTED_TASK",
            is_explicit_chat=True,
        )
        self.assertIn(SEGMENTED_REPLY_PROMPT_HINT, captured_prompts[-1])
        self.assertNotIn("<message_break/>", res_on.summary)
        self.assertIn("<message_break/>", res_on.reply_text)


if __name__ == "__main__":
    unittest.main()

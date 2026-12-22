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
import threading
import time
import unittest
import uuid

from aiohttp.test_utils import TestClient, TestServer

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Apps/MacApp/Runtime"))
sys.path.insert(0, str(ROOT / "Apps/MacApp/Context"))

from backends.agy import (
    AgyAcpClient,
    AgyGateway,
    SegmentedReplyConfig,
    StreamingBubbleChunker,
    compute_bubble_delay,
    should_bypass_segmentation,
    split_into_bubbles,
    stitch_assistant_turns,
)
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
    elif "MULTI_STREAM" in text:
        emit_chunk(sid, "在的呀～刚还在帮你盯进度呢。\n\n")
        time.sleep(0.18)
        if sid in cancelled:
            cancelled.discard(sid)
            emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "cancelled"}})
            return
        emit_chunk(sid, "分段回复的核心其实就是把模型输出按意群拆成 2 到 3 个短气泡，中间保留三点波动。\n\n")
        time.sleep(0.12)
        emit_chunk(sid, "你现在看到的这条就是真流式逐条发出来的，手感还自然吗？")
    elif "CODE_BYPASS" in text:
        emit_chunk(sid, "给你一个最小示例：\n\n```python\ndef hello():\n    return 'muse'\n```\n\n这样代码块绝不会被拆断。")
    elif "BARGE_IN_TEST" in text:
        emit_chunk(sid, "第一条气泡先发出来，马上测试中途插话打断。\n\n")
        emit_chunk(sid, "第二条气泡应该在停顿期被主人新消息直接取消。\n\n")
        emit_chunk(sid, "第三条气泡也不应该落进历史。")
    elif "BARGE_IN_FOLLOWUP" in text:
        emit_chunk(sid, "收到你的插话啦！旧队列已丢弃，直接按新问题回你。")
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
    def test_short_single_beat_not_split(self) -> None:
        text = "在的在的～刚忙完，找我有啥事呀？"
        self.assertEqual(split_into_bubbles(text), [text])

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
        text = "好嘞！<|bubble|>我这就去核实一下，马上告诉你。<|bubble|>顺便帮你把日历也看一眼。"
        bubbles = split_into_bubbles(text)
        self.assertEqual(len(bubbles), 3)
        self.assertEqual(bubbles[0], "好嘞！")

    def test_structured_markdown_bypasses_segmentation(self) -> None:
        code_reply = "给你看下实现：\n\n```python\nprint('hi')\n```\n\n直接跑就行。"
        list_reply = "主要有两个原因：\n\n- 第一个原因\n- 第二个原因"
        heading_reply = "### 总结\n\n第一段\n\n第二段"
        choice_reply = '要不要推进？\n\n```momo-choices\n{"kind":"decision","title":"推进？","reply":"推进"}\n```'
        for sample in (code_reply, list_reply, heading_reply, choice_reply):
            self.assertTrue(should_bypass_segmentation(sample), sample)
            self.assertEqual(split_into_bubbles(sample), [sample])

    def test_max_bubbles_caps_and_merges_tiny_fragments(self) -> None:
        cfg = SegmentedReplyConfig(max_bubbles=3, min_bubble_chars=8)
        text = "第一段开场话术。\n\n嗯。\n\n第二段正式核心结论在这里。\n\n第三段补充细节在这里。\n\n第四段尾巴收口在这里。"
        bubbles = split_into_bubbles(text, cfg)
        self.assertEqual(len(bubbles), 3)
        self.assertIn("嗯。", bubbles[0])
        self.assertIn("第四段尾巴收口", bubbles[-1])

    def test_streaming_chunker_emits_bubble_one_before_finish(self) -> None:
        chunker = StreamingBubbleChunker(SegmentedReplyConfig(max_bubbles=4))
        self.assertEqual(chunker.feed("在的呀～刚忙完。"), [])
        emitted = chunker.feed("\n\n第二段正在流式生成中")
        self.assertEqual(emitted, ["在的呀～刚忙完。"])
        self.assertEqual(chunker.emitted_count, 1)
        emitted2 = chunker.feed("，马上就好啦。\n\n第三段收尾问句？")
        self.assertEqual(emitted2, ["第二段正在流式生成中，马上就好啦。"])
        tail = chunker.finish()
        self.assertEqual(tail, ["第三段收尾问句？"])

    def test_streaming_chunker_suppresses_on_tool_activity(self) -> None:
        chunker = StreamingBubbleChunker()
        chunker.suppress()
        self.assertEqual(chunker.feed("第一段\n\n第二段"), [])
        self.assertEqual(chunker.finish(), [])

    def test_delay_curve_zero_for_first_bounded_for_rest(self) -> None:
        cfg = SegmentedReplyConfig(min_delay_s=0.55, max_delay_s=1.65, jitter_s=0.2)
        self.assertEqual(compute_bubble_delay("任何文字", 0, cfg), 0.0)
        rng = random.Random(42)
        short_d = compute_bubble_delay("好嘞～", 1, cfg, rng=rng)
        long_d = compute_bubble_delay("这是一段稍微长一点的正常聊天回复，需要停顿更自然一些。", 2, cfg, rng=rng)
        self.assertGreaterEqual(short_d, 0.45)
        self.assertLessEqual(short_d, 1.75)
        self.assertGreater(long_d, short_d - 0.2)

    def test_stitch_assistant_turns_merges_same_run_id(self) -> None:
        rows = [
            {"role": "user", "run_id": "r1", "content": "嗨？"},
            {"role": "assistant", "run_id": "r1", "content": "在的在的～"},
            {"role": "assistant", "run_id": "r1", "content": "刚改完气泡脊柱。"},
            {"role": "assistant", "run_id": "r1", "content": "要试试吗？"},
            {"role": "user", "run_id": "r2", "content": "要！"},
        ]
        stitched = stitch_assistant_turns(rows)
        self.assertEqual(len(stitched), 3)
        self.assertEqual(stitched[1]["content"], "在的在的～\n\n刚改完气泡脊柱。\n\n要试试吗？")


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

    async def test_multi_bubble_stream_and_single_push_and_history_stitch(self) -> None:
        push_calls: list[tuple[str, str]] = []
        orig_emit = self.gateway.push.emit

        def _spy_emit(key, kind, **kwargs):
            push_calls.append((str(key), str(kind)))
            return orig_emit(key, kind, **kwargs)

        self.gateway.push.emit = _spy_emit

        run_id = await self._send_chat("MULTI_STREAM 测试分段")
        # Observe intermediate state while run is still active: Bubble 1 committed before run finishes!
        saw_intermediate_bubble = False
        deadline = time.monotonic() + 4.0
        while time.monotonic() < deadline:
            rows = self.gateway.store.db.execute(
                "SELECT content FROM messages WHERE run_id=? AND role='assistant' ORDER BY seq",
                (run_id,),
            ).fetchall()
            run_row = self.gateway.bridge.db.execute("SELECT status FROM chat_runs WHERE run_id=?", (run_id,)).fetchone()
            if len(rows) >= 1 and run_row and run_row["status"] == "started":
                saw_intermediate_bubble = True
                break
            if run_row and run_row["status"] == "completed":
                break
            await asyncio.sleep(0.02)

        status = await self._wait_run_settled(run_id)
        self.assertEqual(status, "completed")
        self.assertTrue(saw_intermediate_bubble, "Expected Bubble 1 to commit while run is still active (typing wave lit)")

        rows = self.gateway.store.db.execute(
            "SELECT content FROM messages WHERE run_id=? AND role='assistant' ORDER BY seq",
            (run_id,),
        ).fetchall()
        self.assertEqual(len(rows), 3)
        self.assertTrue(rows[0]["content"].startswith("在的呀～"))
        self.assertIn("三点波动", rows[1]["content"])
        self.assertIn("手感还自然吗", rows[2]["content"])

        # Mobile push must fire ONLY once (final bubble), not 3 times!
        self.assertEqual(len(push_calls), 1, f"Expected 1 push, got {push_calls}")

        # LLM history excerpt stitches all 3 assistant bubbles of the same run_id into 1 Momo turn.
        excerpt = self.gateway._recent_conversation_excerpt(limit=6)
        self.assertEqual(excerpt.count("[Momo]"), 1)
        self.assertIn("在的呀～", excerpt)
        self.assertIn("手感还自然吗", excerpt)

    async def test_short_reply_and_code_reply_stay_single_bubble(self) -> None:
        r_short = await self._send_chat("SHORT_SINGLE")
        self.assertEqual(await self._wait_run_settled(r_short), "completed")
        short_rows = self.gateway.store.db.execute(
            "SELECT content FROM messages WHERE run_id=? AND role='assistant'", (r_short,)
        ).fetchall()
        self.assertEqual(len(short_rows), 1)

        r_code = await self._send_chat("CODE_BYPASS")
        self.assertEqual(await self._wait_run_settled(r_code), "completed")
        code_rows = self.gateway.store.db.execute(
            "SELECT content FROM messages WHERE run_id=? AND role='assistant'", (r_code,)
        ).fetchall()
        self.assertEqual(len(code_rows), 1)
        self.assertIn("```python", code_rows[0]["content"])

    async def test_barge_in_cancels_remaining_bubbles_cleanly(self) -> None:
        # Use a slightly longer inter-bubble pause so we deterministically barge in after Bubble 1.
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

        run1_rows = self.gateway.store.db.execute(
            "SELECT content FROM messages WHERE run_id=? AND role='assistant' ORDER BY seq", (run1,)
        ).fetchall()
        self.assertEqual(len(run1_rows), 1, f"Unsent bubbles leaked into history: {[r['content'] for r in run1_rows]}")
        self.assertIn("第一条气泡", run1_rows[0]["content"])

        run2_rows = self.gateway.store.db.execute(
            "SELECT content FROM messages WHERE run_id=? AND role='assistant' ORDER BY seq", (run2,)
        ).fetchall()
        self.assertEqual(len(run2_rows), 1)
        self.assertIn("收到你的插话啦", run2_rows[0]["content"])


if __name__ == "__main__":
    unittest.main()

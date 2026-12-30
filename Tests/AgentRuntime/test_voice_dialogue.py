"""Unit tests for the earphone voice assistant dialogue layer (`voice_dialogue.py`).

No real Claude Code process is started: a scripted fake stands in for it.
"""
from __future__ import annotations

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import queue
import stat
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[2]
RUNTIME_DIR = str(REPO_ROOT / "Apps/MacApp/Runtime")
if RUNTIME_DIR not in sys.path:
    sys.path.insert(0, RUNTIME_DIR)

import voice_dialogue as vd


def _stream(kind: str, **fields: object) -> dict:
    return {"type": "stream_event", "event": {"type": kind, **fields}}


def _text(piece: str) -> dict:
    return _stream("content_block_delta", delta={"type": "text_delta", "text": piece})


def _answer(*pieces: str, stop_reason: str = "end_turn") -> list[dict]:
    return [
        _stream("message_start", message={"model": "m"}),
        *[_text(piece) for piece in pieces],
        _stream("message_delta", delta={"stop_reason": stop_reason}),
        _stream("message_stop"),
    ]


RESULT_OK = {"type": "result", "subtype": "success", "is_error": False, "session_id": "sess-1"}
RESULT_STOPPED = {"type": "result", "subtype": "error_during_execution", "is_error": True, "session_id": "sess-1"}


class _FakeStdout:
    def __init__(self) -> None:
        self.lines: queue.Queue[str | None] = queue.Queue()

    def __iter__(self):
        while True:
            line = self.lines.get()
            if line is None:
                return
            yield line


class _FakeStdin:
    def __init__(self, process: "_FakeProcess") -> None:
        self._process = process
        self.closed = False

    def write(self, data: str) -> None:
        if self.closed:
            raise ValueError("closed")
        self._process.on_input(json.loads(data))

    def flush(self) -> None:
        pass

    def close(self) -> None:
        self.closed = True
        self._process.stdout.lines.put(None)


class _FakeProcess:
    """Replays one scripted list of output events per user message."""

    def __init__(self, turns: list[list[dict]], *, on_interrupt: list[dict] | None = None) -> None:
        self.turns = list(turns)
        self.on_interrupt = on_interrupt or []
        self.stdout = _FakeStdout()
        self.stdin = _FakeStdin(self)
        self.received: list[dict] = []
        self.killed = False

    def on_input(self, payload: dict) -> None:
        self.received.append(payload)
        if payload.get("type") == "user":
            events = self.turns.pop(0) if self.turns else []
        else:
            events = self.on_interrupt
        for event in events:
            self.stdout.lines.put(None if event is None else json.dumps(event, ensure_ascii=False) + "\n")

    def poll(self) -> int | None:
        return None

    def wait(self, timeout: float | None = None) -> int:
        return 0

    def kill(self) -> None:
        self.killed = True


class ClauseSplitterTests(unittest.TestCase):
    def _split(self, *chunks: str, **options: int) -> tuple[list[str], vd.ClauseSplitter]:
        splitter = vd.ClauseSplitter(**options)
        clauses: list[str] = []
        for chunk in chunks:
            clauses += splitter.feed(chunk)
        clauses += splitter.flush()
        return clauses, splitter

    def test_first_clause_ends_at_first_comma_after_minimum_length(self) -> None:
        splitter = vd.ClauseSplitter()
        self.assertEqual(splitter.feed("因为阳光穿过大气时，蓝光更容易被散射，"), ["因为阳光穿过大气时，"])
        self.assertEqual(splitter.feed("所以天是蓝的。"), ["蓝光更容易被散射，所以天是蓝的。"])

    def test_short_lead_in_is_not_cut_at_its_comma(self) -> None:
        clauses, _ = self._split("好，回头见。")
        self.assertEqual(clauses, ["好，回头见。"])

    def test_later_clauses_wait_for_sentence_end(self) -> None:
        clauses, _ = self._split("简单说，warmup 是让训练刚开始时别迈太大步。一开始参数是随机的，梯度很乱。")
        self.assertEqual(clauses[1:], ["一开始参数是随机的，梯度很乱。"])

    def test_decimal_point_is_not_a_boundary_even_across_chunks(self) -> None:
        clauses, _ = self._split("大约是 6.", "71 块。", "Version 2.", "1 is out. Next one.")
        self.assertEqual(clauses, ["大约是 6.71 块。", "Version 2.1 is out.", "Next one."])

    def test_long_clause_breaks_at_comma(self) -> None:
        clauses, _ = self._split("第一句话到这里结束。" + "很长的一段话没有句号" * 5 + "，后面还有。", max_chars=20)
        self.assertEqual(len(clauses), 3)
        self.assertTrue(clauses[1].endswith("，"))

    def test_end_marker_is_never_emitted_even_when_split(self) -> None:
        clauses, splitter = self._split("好，回头见。<e", "nd", "/>")
        self.assertEqual(clauses, ["好，回头见。"])
        self.assertTrue(splitter.marker_seen)

    def test_partial_marker_lookalike_is_kept_as_text(self) -> None:
        clauses, splitter = self._split("a 小于 b 写成 a <", " b。")
        self.assertEqual(clauses, ["a 小于 b 写成 a < b。"])
        self.assertFalse(splitter.marker_seen)

    def test_closing_quote_stays_with_its_sentence_or_is_dropped(self) -> None:
        clauses, _ = self._split("他说“先这样吧。”然后就走了。")
        self.assertEqual(clauses, ["他说“先这样吧。”", "然后就走了。"])
        late, _ = self._split("他说“先这样吧。", "”", "然后就走了")
        self.assertEqual(late, ["他说“先这样吧。", "然后就走了"])

    def test_bare_punctuation_is_not_a_clause(self) -> None:
        clauses, _ = self._split("好的。", "！！", "……")
        self.assertEqual(clauses, ["好的。"])


class CommandAndPromptTests(unittest.TestCase):
    def test_command_uses_streaming_print_mode_with_isolated_settings(self) -> None:
        command = vd.build_command(vd.DialogueConfig(workspace=Path("/tmp/w"), system_prompt="P"))
        self.assertEqual(command[:2], ["claude", "-p"])
        for flag in ("--include-partial-messages", "--strict-mcp-config", "--disable-slash-commands",
                     "--no-session-persistence"):
            self.assertIn(flag, command)
        self.assertEqual(command[command.index("--input-format") + 1], "stream-json")
        self.assertEqual(command[command.index("--setting-sources") + 1], "local")
        self.assertEqual(command[command.index("--tools") + 1], "")
        self.assertEqual(command[command.index("--system-prompt") + 1], "P")
        self.assertEqual(command[command.index("--model") + 1], "claude-sonnet-5-6")
        self.assertEqual(command[command.index("--effort") + 1], "medium")

    def test_kept_and_resumed_sessions(self) -> None:
        config = vd.DialogueConfig(workspace=Path("/tmp/w"), tools=("WebSearch", "Read"), keep_session=True,
                                   resume_session_id="abc", effort=None)
        command = vd.build_command(config)
        self.assertNotIn("--no-session-persistence", command)
        self.assertNotIn("--effort", command)
        self.assertEqual(command[command.index("--resume") + 1], "abc")
        self.assertEqual(command[command.index("--tools") + 1], "WebSearch,Read")
        self.assertNotIn("--mcp-config", command)

    def test_servers_with_more_tools(self) -> None:
        config = vd.DialogueConfig(workspace=Path("/tmp/w"), pre_approved_tools=("mcp__momo",), mcp_servers={"momo": {"command": "p"}})
        command = vd.build_command(config)
        self.assertEqual(json.loads(command[command.index("--mcp-config") + 1]), {"mcpServers": {"momo": {"command": "p"}}})
        self.assertEqual(command[command.index("--allowedTools") + 1], "mcp__momo")

    def test_system_prompt_sections(self) -> None:
        prompt = vd.build_system_prompt(cheat_sheet="常说的词：warmup", web_search=True,
                                        project_files={"demo": ["projects/demo/STATUS.md"]})
        self.assertIn(vd.END_MARKER, prompt)
        self.assertIn("WebSearch", prompt)
        self.assertIn("- demo：projects/demo/STATUS.md", prompt)
        self.assertIn("常说的词：warmup", prompt)
        self.assertNotIn("WebSearch", vd.build_system_prompt())
        self.assertNotIn("tell_momo", prompt)
        self.assertIn("tell_momo", vd.build_system_prompt(memory_tools=True))

    def test_heard_note(self) -> None:
        self.assertEqual(vd.with_heard_note("继续", None), "继续")
        self.assertIn("只听到“第一步”", vd.with_heard_note("继续", " 第一步 "))
        self.assertIn("还没念出来", vd.with_heard_note("继续", ""))
        self.assertEqual(vd.with_said_note("在吗", None), "在吗")
        self.assertRegex(vd.with_said_note("在吗", "嘿，早上好！"), "“嘿，早上好！”.*在吗$")


class WorkspaceAndTranscriptTests(unittest.TestCase):
    def test_prepare_workspace_copies_only_listed_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "src"
            source.mkdir()
            (source / "STATUS.md").write_text("now", encoding="utf-8")
            (source / "SECRET.md").write_text("no", encoding="utf-8")
            workspace = Path(tmp) / "ws"
            listed = vd.prepare_workspace(workspace, {"demo": [source / "STATUS.md", source / "MISSING.md"]})
            self.assertEqual(listed, {"demo": ["projects/demo/STATUS.md"]})
            self.assertEqual((workspace / "projects/demo/STATUS.md").read_text(encoding="utf-8"), "now")
            self.assertFalse((workspace / "projects/demo/SECRET.md").exists())

    def test_prepare_workspace_rejects_path_like_names(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            for name in ("../x", "a/b", "..", ""):
                with self.assertRaises(ValueError):
                    vd.prepare_workspace(Path(tmp), {name: []})

    def test_transcript_is_appended_as_private_jsonl(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            log = vd.TranscriptLog(Path(tmp) / "t")
            moment = datetime(2026, 12, 22, 1, 2, 3, tzinfo=timezone.utc)
            path = log.append("user", "嘿", session_id="s", now=moment)
            log.append("assistant", "在", session_id="s", now=moment)
            rows = [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]
            self.assertEqual(path.name, "2026-12-22.jsonl")
            self.assertEqual([(row["role"], row["text"]) for row in rows], [("user", "嘿"), ("assistant", "在")])
            self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)


class SessionTests(unittest.TestCase):
    def _session(self, process: _FakeProcess, **config: object) -> vd.VoiceDialogueSession:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        settings = vd.DialogueConfig(workspace=Path(self._tmp.name) / "ws", **config)
        session = vd.VoiceDialogueSession(settings, popen=lambda *args, **kwargs: process)
        session.start()
        self.addCleanup(session.close)
        return session

    def test_turn_ends_at_message_stop_and_late_result_is_ignored_by_next_turn(self) -> None:
        process = _FakeProcess([
            _answer("因为阳光穿过大气时，", "蓝光更容易被散射。") + [RESULT_OK],
            _answer("因为傍晚阳光走的路更长。") + [RESULT_OK],
        ])
        session = self._session(process)
        first = list(session.ask("为什么天是蓝的？"))
        self.assertEqual([e.text for e in first if isinstance(e, vd.Clause)], ["因为阳光穿过大气时，", "蓝光更容易被散射。"])
        done = first[-1]
        self.assertIsInstance(done, vd.TurnFinished)
        self.assertFalse(done.is_error or done.interrupted or done.end_conversation)
        self.assertEqual(done.text, "因为阳光穿过大气时，蓝光更容易被散射。")
        self.assertIsNotNone(done.first_text_s)

        second = list(session.ask("那晚霞呢？"))
        self.assertEqual([e.text for e in second if isinstance(e, vd.Clause)], ["因为傍晚阳光走的路更长。"])
        self.assertFalse(second[-1].is_error)
        self.assertEqual(session.session_id, "sess-1")

    def test_tool_call_keeps_the_turn_open(self) -> None:
        tool_start = _stream("content_block_start", content_block={"type": "tool_use", "id": "t1", "name": "WebSearch"})
        tool_result = {"type": "user", "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t1", "content": "多云"}]}}
        process = _FakeProcess([
            _answer("我查一下。", stop_reason="tool_use")[:-2] + [tool_start,
                _stream("message_delta", delta={"stop_reason": "tool_use"}), _stream("message_stop"), tool_result]
            + _answer("今天多云，大概零到七度。") + [RESULT_OK],
        ])
        events = list(self._session(process).ask("今天天气怎么样？"))
        self.assertEqual([type(e).__name__ for e in events], ["Clause", "ToolStarted", "ToolFinished", "Clause", "TurnFinished"])
        self.assertEqual((events[1].name, events[2].name, events[2].is_error), ("WebSearch", "WebSearch", False))
        self.assertEqual(events[-1].text, "我查一下。今天多云，大概零到七度。")

    def test_end_marker_ends_the_conversation_without_being_spoken(self) -> None:
        process = _FakeProcess([_answer("好，回头见。<end", "/>") + [RESULT_OK]])
        events = list(self._session(process).ask("先这样吧。"))
        self.assertEqual([e.text for e in events if isinstance(e, vd.Clause)], ["好，回头见。"])
        self.assertTrue(events[-1].end_conversation)
        self.assertEqual(events[-1].text, "好，回头见。")

    def test_interrupt_stops_the_turn_and_the_session_continues(self) -> None:
        process = _FakeProcess(
            [[_stream("message_start", message={}), _text("好的，整个过程就是先认识，")], _answer("我才说了个开头。") + [RESULT_OK]],
            on_interrupt=[{"type": "control_response", "response": {"subtype": "success"}}, RESULT_STOPPED],
        )
        session = self._session(process)
        turn = session.ask("详细讲讲。")
        self.assertEqual(next(turn).text, "好的，整个过程就是先认识，")
        session.interrupt()
        done = list(turn)[-1]
        self.assertTrue(done.interrupted)
        self.assertFalse(done.is_error)

        follow_up = list(session.ask("说到哪了？", heard_text="好的"))
        self.assertFalse(follow_up[-1].interrupted)
        self.assertEqual(follow_up[-1].text, "我才说了个开头。")
        sent = [p for p in process.received if p.get("type") == "user"][-1]["message"]["content"][0]["text"]
        self.assertTrue(sent.startswith("（你上一句我只听到“好的”"))
        self.assertEqual(process.received[1]["request"], {"subtype": "interrupt"})

    def test_process_exit_reports_an_error_and_marks_the_session_dead(self) -> None:
        process = _FakeProcess([[_stream("message_start", message={}), _text("半句话"), None]])
        session = self._session(process)
        done = list(session.ask("你好"))[-1]
        self.assertTrue(done.is_error)
        self.assertFalse(session.alive)
        with self.assertRaises(vd.DialogueUnavailable):
            list(session.ask("还在吗"))

    def test_turn_timeout(self) -> None:
        session = self._session(_FakeProcess([[]]), turn_timeout_s=0.05)
        done = list(session.ask("你好"))[-1]
        self.assertTrue(done.timed_out and done.is_error)

    def test_failed_result_before_any_message_is_an_error(self) -> None:
        failure = {"type": "result", "subtype": "error_during_execution", "is_error": True}
        done = list(self._session(_FakeProcess([[failure]])).ask("你好"))[-1]
        self.assertTrue(done.is_error)
        self.assertFalse(done.interrupted)

    def test_start_retries_once_when_the_binary_is_briefly_missing(self) -> None:
        process = _FakeProcess([_answer("好") + [RESULT_OK]])
        attempts: list[int] = []
        naps: list[float] = []

        def popen(*args: object, **kwargs: object) -> _FakeProcess:
            attempts.append(1)
            if len(attempts) == 1:
                raise FileNotFoundError("claude")
            return process

        with tempfile.TemporaryDirectory() as tmp:
            session = vd.VoiceDialogueSession(vd.DialogueConfig(workspace=Path(tmp) / "ws"), popen=popen, sleep=naps.append)
            session.start()
            self.assertEqual((len(attempts), naps), (2, [1.0]))
            self.assertFalse(session.warm_up().is_error)
            session.close()

            def always_missing(*args: object, **kwargs: object) -> _FakeProcess:
                raise FileNotFoundError("claude")

            broken = vd.VoiceDialogueSession(vd.DialogueConfig(workspace=Path(tmp) / "ws"), popen=always_missing,
                                             sleep=naps.append)
            with self.assertRaises(vd.DialogueUnavailable):
                broken.start()


if __name__ == "__main__":
    unittest.main()

"""The tools the earphone voice assistant may use in a call, against a fake MoMo. All content is made up."""
from __future__ import annotations

import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "Apps/MacApp/Runtime"))

import voice_memory as vm
import voice_tools

FAKE = str(Path(__file__).with_name("fake_momo_cli.py"))


class ToolTests(unittest.TestCase):
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.momo = self.root / "momo"
        self.momo.mkdir()
        self.cli = vm.MomoCli([sys.executable, FAKE, str(self.momo)])
        self.outbox = vm.Outbox(self.root / "outbox")
        self.tools = voice_tools.MemoryTools(self.cli, self.outbox)

    def test_what_is_remembered_is_read_by_the_next_call(self) -> None:
        text, done = self.tools.call("remember", {"text": "- 风筝 1 月 9 日试飞"})
        self.assertTrue(done, text)
        self.assertIn("风筝 1 月 9 日试飞", vm.build_cheat_sheet(memory_dir=self.momo)[0])

    def test_a_correction_replaces_the_old_words(self) -> None:
        self.tools.call("remember", {"text": "- 风筝线是红的", "about": "user"})
        text, done = self.tools.call("remember", {"text": "- 风筝线是蓝的", "about": "user", "replaces": "- 风筝线是红的"})
        self.assertTrue(done, text)
        self.assertEqual((self.momo / "USER.md").read_text(encoding="utf-8"), "- 风筝线是蓝的")

    def test_a_correction_that_matches_nothing_shows_what_is_there(self) -> None:
        self.tools.call("remember", {"text": "风筝线是红的"})
        text, done = self.tools.call("remember", {"text": "风筝线是蓝的", "replaces": "线是绿的"})
        self.assertFalse(done)
        self.assertIn("风筝线是红的", text)

    def test_search_finds_a_word_of_a_note(self) -> None:
        self.tools.call("remember", {"text": "风筝线是红的"})
        self.assertIn("风筝线是红的", self.tools.call("search_memory", {"query": "风筝线", "other_words": ["纸鸢"]})[0])
        self.assertEqual(self.tools.call("search_memory", {"query": "潜水艇"}), ("没有找到。", True))
        self.assertEqual(self.tools.call("read_memory", {"id": "note:x", "revision": "r1", "offset": 0}), ("整段原文", True))

    def test_words_reach_momo_unchanged(self) -> None:
        text, done = self.tools.call("tell_momo", {"words": "帮我查查这个怎么补", "context": "风筝的破洞"})
        self.assertTrue(done, text)
        self.assertEqual((self.momo / "chat.txt").read_text(encoding="utf-8"), "【耳机里说的】帮我查查这个怎么补\n（说的是：风筝的破洞）\0")
        self.assertEqual(self.outbox.waiting(), [])

    def test_words_wait_when_momo_is_down_and_go_out_later(self) -> None:
        (self.momo / "down").touch()
        self.assertFalse(self.tools.call("tell_momo", {"words": "记一下买胶水"})[1])
        (self.momo / "down").unlink()
        vm.HandOver(self.cli, vm.CallLog(self.root / "calls"), self.outbox).flush()
        self.assertIn("记一下买胶水", (self.momo / "chat.txt").read_text(encoding="utf-8"))

    def test_todos_come_from_momo_and_from_reminders(self) -> None:
        text, done = self.tools.call("today_todos", {})
        self.assertTrue(done)
        self.assertIn("买牛奶", text)
        self.assertIn("买灯泡", text)

    def test_reminders_that_hang_are_left_out_and_not_asked_again(self) -> None:
        (self.momo / "asking").touch()
        with mock.patch.object(voice_tools, "REMINDERS_TIMEOUT_S", 1.0):
            started = time.monotonic()
            for _ in range(2):
                text, done = self.tools.call("today_todos", {})
                self.assertTrue(done)
                self.assertIn("买牛奶", text)
                self.assertIn("提醒事项：这次没读到", text)
        self.assertLess(time.monotonic() - started, 5)
        self.assertEqual((self.momo / "asked.jsonl").read_text(encoding="utf-8").count("search_reminders"), 1)

    def test_a_momo_that_hangs_gives_a_plain_answer(self) -> None:
        (self.momo / "slow").touch()
        with mock.patch.object(voice_tools, "TOOL_TIMEOUT_S", 0.3):
            self.assertEqual(self.tools.call("search_memory", {"query": "风筝"}), (voice_tools.NO_ANSWER, False))
            self.assertIn("没读到", self.tools.call("today_todos", {})[0])

    def test_wrong_calls_are_answered(self) -> None:
        self.assertFalse(self.tools.call("call", {"name": "x"})[1])
        self.assertFalse(self.tools.call("remember", {"wrong": 1})[1])

    def test_the_server_speaks_the_protocol(self) -> None:
        config = voice_tools.server_config(f"'{sys.executable}' '{FAKE}' '{self.momo}'", self.root / "outbox")["momo"]
        requests = [{"id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}}, {"method": "notifications/initialized"},
                    {"id": 2, "method": "tools/list"}, {"id": 3, "method": "resources/list"},
                    {"id": 4, "method": "tools/call", "params": {"name": "remember", "arguments": {"text": "风筝线是红的"}}}]
        done = subprocess.run([config["command"], *config["args"]], input="".join(json.dumps(item) + "\n" for item in requests),
                              capture_output=True, text=True, encoding="utf-8", timeout=20)
        answers = {item["id"]: item for item in map(json.loads, io.StringIO(done.stdout))}
        self.assertEqual(answers[1]["result"]["protocolVersion"], "2025-06-18")
        self.assertEqual([tool["name"] for tool in answers[2]["result"]["tools"]],
                         ["remember", "search_memory", "read_memory", "tell_momo", "today_todos"])
        self.assertIn("error", answers[3])
        self.assertFalse(answers[4]["result"]["isError"])


if __name__ == "__main__":
    unittest.main()

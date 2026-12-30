"""Asking and telling the user's projects from the earphone, with made-up projects and a fake `claude`."""
from __future__ import annotations

import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "Apps/MacApp/Runtime"))

import voice_memory as vm
import voice_projects as vp

FAKE = str(Path(__file__).with_name("fake_claude_cloud.py"))
KITE, POND = "session_01kite", "session_02pond"


class RuleTests(unittest.TestCase):
    def test_what_needs_a_yes_is_found_in_the_words(self) -> None:
        for words, risk in (("把新固件烧录进去", "烧录、上电、接线"), ("给板子上电试试", "烧录、上电、接线"), ("旧日志都删了吧", "删东西"),
                            ("给老师发邮件说一声", "往外发"), ("再买两个风筝轮", "买东西"), ("线轮换成蓝色的", None)):
            self.assertEqual(vp.risk_of(words), risk, words)

    def test_only_a_clear_yes_is_a_yes(self) -> None:
        for words in ("对，转过去", "好的没问题", "可以，转吧", "嗯对对对", "yes, go ahead"):
            self.assertTrue(vp.says_yes(words), words)
        for words in ("先别转", "不对，是另一块板子", "等一下，我想想", "算了吧", "今天天气怎么样", "对，但是换成明天"):
            self.assertFalse(vp.says_yes(words), words)


class ProjectToolTests(unittest.TestCase):
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.claude = self.root / "claude"
        (self.claude / "sessions").mkdir(parents=True)
        (self.claude / "projects/-kite").mkdir(parents=True)
        (self.claude / "sessions/7.json").write_text(json.dumps({"sessionId": "aa-bb", "bridgeSessionId": KITE}))
        self.history = self.claude / "projects/-kite/aa-bb.jsonl"
        self.history.write_text("")
        listed = self.root / "projects.json"
        listed.write_text(json.dumps([
            {"name": "风筝", "aliases": ["那个纸鸢", "Kite"], "session_id": KITE, "kind": "hub"},
            {"name": "鱼塘", "session_id": POND}, {"name": "没有会话的"}, {"name": "坏的", "session_id": "--help"}]), encoding="utf-8")
        environment = mock.patch.dict(os.environ, {"CLAUDE_CONFIG_DIR": str(self.claude)})
        environment.start()
        self.addCleanup(environment.stop)
        self.heard = vp.HeardTurns(self.root / "heard.json")
        self.inbox = vp.Inbox(self.root / "inbox")
        self.projects = vp.load_projects(listed)
        self.tools = self.toolbox(wait_s=5)

    def toolbox(self, wait_s: float) -> vp.ProjectTools:
        return vp.ProjectTools(self.projects, self.heard, self.inbox, claude=[sys.executable, FAKE, str(self.claude)], wait_s=wait_s)

    def sent(self) -> list[list[str]]:
        path = self.claude / "sent.jsonl"
        return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()] if path.exists() else []

    def answer(self, text: str, after_s: float = 0) -> None:
        (self.claude / "answer.txt").write_text(text, encoding="utf-8")
        (self.claude / "delay.txt").write_text(str(after_s))

    def test_only_complete_entries_are_projects(self) -> None:
        self.assertEqual([project.name for project in self.projects], ["风筝", "鱼塘"])

    def test_an_idea_goes_out_in_the_users_words(self) -> None:
        self.heard.add("跟纸鸢那边说，尾巴可以再长一点。")
        text, done = self.tools.call("tell_project", {"project": "kite", "words": "尾巴可以再长一点", "kind": "都不是"})
        self.assertTrue(done, text)
        self.assertEqual(self.sent(), [[KITE, "[MoMo 耳机转达] 她在耳机里说的原话：\n尾巴可以再长一点"]])

    def test_an_unknown_project_gets_nothing(self) -> None:
        self.heard.add("问一下潜水艇那边修好了没有")
        for tool in ("ask_project", "tell_project"):
            text, done = self.tools.call(tool, {"project": "潜水艇", "words": "修好了没有"})
            self.assertFalse(done)
            self.assertIn("风筝（也叫那个纸鸢、Kite）", text)
        self.assertEqual(self.sent(), [])

    def test_words_the_user_did_not_say_are_not_sent(self) -> None:
        self.heard.add("尾巴可以再长一点")
        for words in ("请把尾巴加长到两米", "", "。"):
            self.assertFalse(self.tools.call("tell_project", {"project": "风筝", "words": words, "kind": "都不是"})[1], words)
        self.assertEqual(self.sent(), [])

    def test_a_question_is_answered_in_the_call(self) -> None:
        self.heard.add("风筝的线用的是多粗的？")
        self.answer("用的是 0.8 毫米的线。", after_s=0.5)
        text, done = self.tools.call("ask_project", {"project": "风筝", "words": "风筝的线用的是多粗的"})
        self.assertTrue(done, text)
        self.assertIn("0.8 毫米", text)
        self.assertNotIn("先看一下记录", text)
        self.assertEqual(self.inbox.waiting(), [])

    def test_a_late_answer_waits_for_the_next_call(self) -> None:
        self.heard.add("风筝的线用的是多粗的？")
        self.answer("用的是 0.8 毫米的线。", after_s=1.0)
        text, _ = self.toolbox(wait_s=0.3).call("ask_project", {"project": "风筝", "words": "风筝的线用的是多粗的"})
        self.assertIn("还没回", text)
        self.assertEqual(self.inbox.sheet(), "")
        self.assertIn("还没回", self.tools.call("project_answers", {})[0])
        ends = time.monotonic() + 10
        while not self.inbox.sheet() and time.monotonic() < ends:
            time.sleep(0.1)
        sheet, _ = vm.build_cheat_sheet(memory_dir=None, project_answers=self.inbox.sheet())
        self.assertIn("0.8 毫米", sheet)
        number = self.inbox.waiting()[0][0]
        self.assertIn(number, sheet)
        self.assertEqual(self.tools.call("project_answers", {"told": [number]}), ("没有别的了。", True))
        self.assertEqual(self.inbox.sheet(), "")

    def test_an_answer_the_user_talked_over_is_kept(self) -> None:
        self.heard.add("风筝的线用的是多粗的？")
        self.answer("用的是 0.8 毫米的线。", after_s=1.5)
        threading.Timer(0.6, self.tools.cancel).start()
        started = time.monotonic()
        self.tools.call("ask_project", {"project": "风筝", "words": "风筝的线用的是多粗的"})
        self.assertLess(time.monotonic() - started, 1.4)
        self.assertEqual(len(self.inbox.waiting()), 1)

    def test_a_session_elsewhere_is_asked_without_waiting(self) -> None:
        self.heard.add("鱼塘的水换了没有？")
        text, done = self.tools.call("ask_project", {"project": "鱼塘", "words": "鱼塘的水换了没有"})
        self.assertTrue(done)
        self.assertIn("App 里看", text)
        self.assertEqual(self.sent()[0][0], POND)

    def test_nothing_is_kept_of_a_question_that_did_not_go_out(self) -> None:
        (self.claude / "down").touch()
        self.heard.add("风筝的线用的是多粗的？")
        text, done = self.tools.call("ask_project", {"project": "风筝", "words": "风筝的线用的是多粗的"})
        self.assertFalse(done)
        self.assertIn("没转成", text)
        self.assertEqual(self.inbox.waiting(), [])

    def test_flashing_goes_out_only_after_a_yes(self) -> None:
        self.heard.add("让风筝那边把新固件烧录进去。")
        text, done = self.tools.call("tell_project", {"project": "风筝", "words": "把新固件烧录进去", "kind": "都不是"})
        self.assertTrue(done)
        self.assertIn("还没转", text)
        self.assertFalse(self.tools.call("confirm_tell", {})[1])  # the user has not said anything since
        self.assertEqual(self.sent(), [])

        self.tools.call("tell_project", {"project": "风筝", "words": "把新固件烧录进去", "kind": "都不是"})
        self.heard.add("对。")
        self.assertIn("太短", self.tools.call("confirm_tell", {})[0])
        self.heard.add("对，转过去。")
        text, done = self.tools.call("confirm_tell", {})
        self.assertTrue(done, text)
        self.assertEqual(self.sent(), [[KITE, "[MoMo 耳机转达] 她在耳机里说的原话：\n把新固件烧录进去\n她已在耳机里口头确认"]])
        self.assertFalse(self.tools.call("confirm_tell", {})[1])
        self.assertEqual(len(self.sent()), 1)

    def test_anything_else_does_not_let_it_out(self) -> None:
        for answer in (["先别转"], ["今天星期几"], ["今天星期几", "对，转过去"]):
            self.heard.clear()
            self.heard.add("让风筝那边把旧日志都删了")
            self.tools.call("tell_project", {"project": "风筝", "words": "把旧日志都删了", "kind": "删东西"})
            for turn in answer:
                self.heard.add(turn)
            self.assertFalse(self.tools.call("confirm_tell", {})[1], answer)
        self.assertEqual(self.sent(), [])

    def test_a_request_dressed_as_a_question_needs_a_yes_too(self) -> None:
        self.heard.add("能不能把旧日志删掉")
        self.assertIn("还没转", self.tools.call("ask_project", {"project": "风筝", "words": "能不能把旧日志删掉"})[0])
        self.heard.add("旧日志删了没有")
        self.tools.call("ask_project", {"project": "鱼塘", "words": "旧日志删了没有"})
        self.assertEqual([message.split("\n")[1] for _, message in self.sent()], ["旧日志删了没有"])

    def test_the_server_offers_the_projects_by_name(self) -> None:
        self.assertEqual([tool["name"] for tool in self.tools.tools], ["ask_project", "tell_project", "confirm_tell", "project_answers"])
        self.assertIn("也叫那个纸鸢、Kite", self.tools.tools[0]["inputSchema"]["properties"]["project"]["description"])


if __name__ == "__main__":
    unittest.main()

"""What the earphone voice assistant reads from MoMo's memory and hands over to it. All content is made up."""
from __future__ import annotations

from datetime import datetime, timedelta
import json
from pathlib import Path
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "Apps/MacApp/Runtime"))

import voice_memory as vm

NOW = datetime(2026, 1, 5, 20, 0).astimezone()


def line(role: str, text: str) -> dict:
    return {"at": NOW.isoformat(timespec="seconds"), "role": role, "text": text}


class MemoryTestCase(unittest.TestCase):
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.momo = self.root / "momo"
        self.momo.mkdir()
        self.cli = vm.MomoCli([sys.executable, str(Path(__file__).with_name("fake_momo_cli.py")), str(self.momo)])
        self.calls = vm.CallLog(self.root / "calls")
        self.outbox = vm.Outbox(self.root / "outbox")
        self.hand_over = vm.HandOver(self.cli, self.calls, self.outbox)

    def asked(self) -> list[list[str]]:
        log = self.momo / "asked.jsonl"
        return [json.loads(item) for item in log.read_text(encoding="utf-8").splitlines()] if log.exists() else []


class CheatSheetTests(MemoryTestCase):
    def test_reads_what_exists_and_counts_characters_only(self) -> None:
        (self.momo / "USER.md").write_text("喜欢爬山", encoding="utf-8")
        (self.momo / "MIND.md").write_text("想学做面包", encoding="utf-8")
        projects = self.root / "projects.md"
        projects.write_text("风筝：线买好了", encoding="utf-8")
        text, sizes = vm.build_cheat_sheet(memory_dir=self.momo, calls=self.calls, project_directory=projects, now=NOW)
        for part in ("喜欢爬山", "想学做面包", "风筝：线买好了"):
            self.assertIn(part, text)
        self.assertEqual(sizes, {"USER.md": 4, "MIND.md": 5, "projects": 7})

    def test_nothing_to_read_is_an_empty_sheet(self) -> None:
        self.assertEqual(vm.build_cheat_sheet(now=NOW), ("", {}))
        self.assertEqual(vm.build_cheat_sheet(memory_dir=self.root / "none", calls=self.calls,
                                              project_directory=self.root / "none.md", now=NOW), ("", {}))

    def test_a_long_note_keeps_its_newest_entry(self) -> None:
        (self.momo / "MEMORY.md").write_text("开头" + "旧" * 9000 + "\n§\n刚记的事", encoding="utf-8")
        [(_, _, text)] = vm.read_memory(self.momo)
        self.assertLessEqual(len(text), 4000)
        self.assertTrue(text.startswith("开头"))
        self.assertTrue(text.endswith("刚记的事"))

    def test_recent_calls_are_newest_first_and_no_older_than_two_days(self) -> None:
        for hours, words in ((60, "太早的话"), (30, "昨天的话"), (1, "刚才的话")):
            self.calls.save(NOW - timedelta(hours=hours), [line("user", words), line("assistant", "好呀")])
        text = self.calls.recent(NOW)
        self.assertNotIn("太早的话", text)
        self.assertLess(text.index("刚才的话"), text.index("昨天的话"))

    def test_recent_calls_stay_within_their_size(self) -> None:
        for minutes in range(1, 30):
            self.calls.save(NOW - timedelta(minutes=minutes), [line("user", "说" * 700)])
        self.assertLessEqual(len(self.calls.recent(NOW)), vm.RECENT_CALLS_MAX_CHARS)

    def test_a_call_without_a_word_from_the_user_is_not_kept(self) -> None:
        self.assertIsNone(self.calls.save(NOW, [line("assistant", "在呢")]))
        self.assertEqual(self.calls.waiting(), [])


class HandOverTests(MemoryTestCase):
    def chat(self) -> list[str]:
        chat = self.momo / "chat.txt"
        return chat.read_text(encoding="utf-8").split("\0")[:-1] if chat.exists() else []

    def test_a_call_becomes_one_chat_message_and_no_note(self) -> None:
        self.calls.save(NOW, [line("user", "风筝线断了"), line("assistant", "换根粗的吧")])
        self.assertEqual(self.hand_over.flush(), {"calls": 1, "words": 0, "waiting": 0})
        message, = self.chat()
        for part in ("2026-01-05 20:00:00", "第 1 条，共 1 条", "只回一个“好”字", "20:00 用户：风筝线断了\n20:00 MoMo：换根粗的吧"):
            self.assertIn(part, message)
        self.assertEqual([item[0] for item in self.asked()], ["chat"])
        self.assertEqual(self.hand_over.flush(), {"calls": 0, "words": 0, "waiting": 0})

    def test_a_call_of_hello_and_goodbye_is_not_sent(self) -> None:
        self.calls.save(NOW, [line("assistant", "嘿，晚上好！"), line("user", "嗯，没事了，先这样，拜拜。")])
        self.calls.save(NOW, [line("user", "Hey MoMo, bye bye!")])
        self.assertEqual(self.hand_over.flush(), {"calls": 0, "words": 0, "waiting": 0})
        self.assertEqual((self.asked(), self.calls.waiting()), ([], []))
        for text in ("买灯泡", "好的，那明天几点？", "Is it raining?"):
            self.assertTrue(vm.has_content({"lines": [line("user", text)]}), text)

    def test_a_call_waits_while_momo_cannot_take_it(self) -> None:
        (self.momo / "down").touch()
        self.calls.save(NOW, [line("user", "风筝线断了")])
        self.assertEqual(self.hand_over.flush()["waiting"], 1)
        (self.momo / "down").unlink()
        self.assertEqual(self.hand_over.flush()["calls"], 1)
        self.assertEqual(len(self.chat()), 1)

    def test_a_try_that_got_through_unnoticed_is_not_repeated(self) -> None:
        (self.momo / "half").touch()
        self.cli.call = lambda *a, _call=self.cli.call, **k: _call(*a, **{**k, "timeout_s": 0.5})
        self.calls.save(NOW, [line("user", "风筝线断了")])
        self.outbox.put("记一下买线")
        self.assertEqual(self.hand_over.flush()["waiting"], 2)
        (self.momo / "half").unlink()
        self.assertEqual(self.hand_over.flush(), {"calls": 1, "words": 1, "waiting": 0})
        self.assertEqual(len(self.chat()), 2)

    def test_words_that_waited_arrive_before_the_record_of_the_call(self) -> None:
        self.calls.save(NOW, [line("user", "记一下买线")])
        self.outbox.put("【耳机里说的】记一下买线")
        self.hand_over.flush()
        self.assertEqual([item[:6] for item in self.chat()], ["【耳机里说的", "【耳机通话记"])

    def test_a_long_call_is_split_and_goes_on_where_it_stopped(self) -> None:
        said = [f"{number}" + "说" * 300 for number in range(30)] + ["长" * 9000]
        self.calls.save(NOW, [line("user", text) for text in said])
        deliver, tries = self.hand_over._deliver_words, []

        def broken_after_two(message: str, *, look_first: bool) -> bool:
            tries.append(message)
            return len(tries) != 3 and deliver(message, look_first=look_first)

        self.hand_over._deliver_words = broken_after_two
        self.assertEqual(self.hand_over.flush()["waiting"], 1)
        self.assertEqual(len(self.chat()), 2)
        self.assertEqual(self.hand_over.flush()["calls"], 1)
        chat = self.chat()
        for number, message in enumerate(chat, 1):
            self.assertIn(f"第 {number} 条，共 {len(chat)} 条", message)
            self.assertLessEqual(len(message), vm.CALL_MESSAGE_MAX_CHARS)
        sent = "".join(message.partition("\n\n")[2] for message in chat)
        self.assertEqual((sent.count("说"), sent.count("长")), (9000, 9000))

    def test_a_missing_program_raises_nothing(self) -> None:
        self.calls.save(NOW, [line("user", "风筝线断了")])
        nobody = vm.HandOver(vm.MomoCli([str(self.root / "no-such-program")]), self.calls, self.outbox)
        self.assertEqual(nobody.flush()["waiting"], 1)


if __name__ == "__main__":
    unittest.main()

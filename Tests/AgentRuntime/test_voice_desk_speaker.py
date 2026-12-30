"""Whose voice a turn is (`Tools/VoiceDesk`): the scoring program, the rule, and what the bench does with it.

The program is a few lines of Python that take the loudness of a turn as its score; no model
and no recording is needed.
"""
from __future__ import annotations

import argparse
from concurrent.futures import Future
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[2]
for folder in ("Apps/MacApp/Runtime", "Tools/VoiceDesk"):
    if str(REPO_ROOT / folder) not in sys.path:
        sys.path.insert(0, str(REPO_ROOT / folder))

if importlib.util.find_spec("numpy") is None:
    raise unittest.SkipTest("needs the bench's environment")

import numpy as np

import audio
import desk as desk_module
import rules
import speaker_check

PROGRAM = f"""
import sys, time
sys.path.insert(0, {str(REPO_ROOT / "Apps/MacApp/Runtime")!r})
from array import array
from voice_tts import read_message, write_message
out = sys.stdout.buffer
write_message(out, {{"type": "ready"}})
while (message := read_message(sys.stdin.buffer)) is not None:
    header, pcm = message
    score = round(array("h", pcm)[0] / 32768, 2)
    if score == 0.9:
        time.sleep(60)
    elif score == 0.8:
        write_message(out, {{"type": "error", "id": header["id"], "message": "no speech"}})
    elif score == 0.7:
        break
    else:
        write_message(out, {{"type": "score", "id": header["id"], "score": score}})
"""


def turn(score: float, seconds: float = 2.0) -> list[np.ndarray]:
    return [np.full(audio.FRAME_SAMPLES, score, np.float32)] * round(seconds / audio.FRAME_S)


class SpeakerCheckTests(unittest.TestCase):
    def check(self, *command: str, **options: float) -> speaker_check.SpeakerCheck:
        check = speaker_check.SpeakerCheck(command or (sys.executable, "-B", "-c", PROGRAM), **options)
        self.addCleanup(check.close)
        check.prepare().result(timeout=10)
        return check

    def test_every_turn_gets_its_own_score(self) -> None:
        check = self.check()
        scores = [check.score(turn(score, seconds), 1.0) for score, seconds in ((0.5, 20), (0.25, 1), (0.1, 3))]
        self.assertEqual([score.result(timeout=10) for score in scores], [0.5, 0.25, 0.1])

    def test_a_turn_it_cannot_score_does_not_stop_it(self) -> None:
        check = self.check()
        with self.assertRaisesRegex(speaker_check.CheckUnavailable, "no speech"):
            check.score(turn(0.8), 1.0).result(timeout=10)
        self.assertEqual(check.score(turn(0.5), 1.0).result(timeout=10), 0.5)

    def test_a_stuck_or_stopped_program_is_started_again(self) -> None:
        check = self.check(score_timeout_s=0.3)
        for broken in (0.9, 0.7):
            with self.assertRaises(speaker_check.CheckUnavailable):
                check.score(turn(broken), 1.0).result(timeout=10)
            with self.assertRaisesRegex(speaker_check.CheckUnavailable, "not running"):
                check.score(turn(0.5), 1.0).result(timeout=10)
            check.prepare()
            self.assertEqual(check.score(turn(0.5), 1.0).result(timeout=10), 0.5)

    def test_a_program_that_is_not_there_gives_no_scores(self) -> None:
        with self.assertLogs("voice_desk", "WARNING"):
            check = self.check("/nowhere/speaker-program")
        with self.assertRaises(speaker_check.CheckUnavailable):
            check.score(turn(0.5), 1.0).result(timeout=10)


class SpeakerGateTests(unittest.TestCase):
    def setUp(self) -> None:
        self.gate = rules.SpeakerGate(threshold=0.4, min_seconds=1.6)

    def judge(self, speech_s: float, score: float | None) -> tuple[str, int]:
        return self.gate.judge(speech_s, score), self.gate.rejected

    def test_the_score_decides(self) -> None:
        self.assertEqual(self.judge(2.0, 0.4), ("pass", 0))
        self.assertEqual(self.judge(2.0, 0.39), ("fail", 1))
        self.assertEqual(self.judge(2.0, 0.1), ("fail", 2))
        self.assertEqual(self.judge(2.0, 0.6), ("pass", 0))

    def test_a_short_turn_goes_the_way_of_the_one_before(self) -> None:
        self.assertEqual(self.judge(0.5, 0.1), ("too_short", 0))  # the first of the call
        self.assertEqual(self.judge(2.0, 0.1), ("fail", 1))
        self.assertEqual(self.judge(0.5, 0.9), ("too_short", 2))
        self.assertEqual(self.judge(2.0, 0.9), ("pass", 0))
        self.assertEqual(self.judge(0.5, 0.1), ("too_short", 0))

    def test_without_a_score_a_turn_passes(self) -> None:
        self.judge(2.0, 0.1)
        self.assertEqual(self.judge(2.0, None), ("no_score", 0))


class FakeSpeaker:
    sample_rate = 16000

    def __init__(self) -> None:
        self.calls: list[str] = []

    def __getattr__(self, name: str):
        return lambda *args: self.calls.append(name)

    def played_s(self) -> float:
        return 1.0


class DeskTests(unittest.TestCase):
    """A bench in the middle of a call. Turns are handed to it; what it starts, stops and logs is collected."""

    def desk(self, mode: str) -> desk_module.Desk:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        args = argparse.Namespace(
            data_dir=Path(folder.name), voice_packs=None, engine_pythons={}, vad_model=Path("-"), asr_model=Path("-"),
            turn_model=None, wakeword_model=None, speaker="Vivian", memory_dir=None, momo_cli=None, projects=None,
            speaker_mode=mode, speaker_check="program", speaker_threshold=0.4, speaker_min_seconds=1.6,
            speaker_hang_up_after=3)
        with mock.patch.object(desk_module.models, "SpeechFlag"), mock.patch.object(desk_module.models, "Recognizer"), \
                mock.patch.object(desk_module.speaker_check, "SpeakerCheck"):
            desk = desk_module.Desk(args, SimpleNamespace(notify=lambda event: None, dropped=0))
        desk.asr.last_ms = 0.0
        self.scores: list[Future] = []
        desk.speaker_check.score = lambda frames, speech_s: self.scores.pop(0)
        self.answered: list[str] = []
        desk.start_reply = lambda event: self.answered.append(event.text)
        desk.speaker = FakeSpeaker()
        desk.mode = "conv"
        desk.conv = {"id": 1, "turn": 0, "started": time.monotonic(), "warm_s": None, "at": None, "lines": []}
        desk.listen()
        return desk

    def hear(self, desk: desk_module.Desk, text: str, score: float | None, speech_s: float = 2.0) -> Future:
        future: Future = Future()
        if score is not None:
            future.set_result(score)
        self.scores.append(future)
        for kind in ("paused", "done"):
            desk.on_turn_event(rules.TurnEvent(kind, text, "finished", speech_s=speech_s, frames=(1,)))
        return future

    def logged(self, desk: desk_module.Desk, kind: str = "speaker") -> list[dict]:
        lines = (desk.dir / "events.jsonl").read_text(encoding="utf-8").splitlines()
        return [event for event in map(json.loads, lines) if event["kind"] == kind]

    def answering(self, desk: desk_module.Desk) -> dict:
        """The bench is in the middle of an answer."""
        desk.reply = mock.Mock()
        desk.reply.heard_text.return_value = "前半句"
        desk.monitor = rules.BargeInMonitor(lambda frames: "", lambda: "")
        desk.conv_state = "replying"
        desk.reply_state = {"text": "前半句后半句", "finished": True, "interrupted": False, "held": False, "phrase": None,
                            "phrase_at": None, "phrase_s": 0.0, "first_audio": 1.0, "first_clause": 1.0,
                            "turn": {"type": "turn", "waited_s": 0.7}}
        desk.speaker.calls.clear()
        return desk.reply_state

    CUT_IN = rules.BargeInEvent("interrupt", "你们看这个", "words", 0.8, (1,), True)

    def test_observing_writes_scores_down_and_answers_everyone(self) -> None:
        desk = self.desk("observe")
        self.hear(desk, "是我", 0.6)
        self.hear(desk, "是别人", 0.1)
        late = self.hear(desk, "还没算完", None)
        self.assertEqual(self.answered, ["是我", "是别人", "还没算完"])
        late.set_result(0.5)
        self.assertEqual([(event["result"], event["passed"], event["score"]) for event in self.logged(desk)],
                         [("pass", True, 0.6), ("fail", False, 0.1), ("pass", True, 0.5)])

    def test_only_the_user_is_answered(self) -> None:
        desk = self.desk("enforce")
        self.hear(desk, "是别人", 0.1)
        self.assertEqual((self.answered, desk.conv_state), ([], "listening"))
        self.hear(desk, "好的", 0.9, speech_s=0.5)  # too short to tell: still the other one
        self.assertEqual(self.answered, [])
        self.hear(desk, "是我", 0.6)
        self.assertEqual(self.answered, ["是我"])

    def test_a_late_or_missing_score_lets_the_turn_pass(self) -> None:
        desk = self.desk("enforce")
        started = time.monotonic()
        late = self.hear(desk, "还没算完", None)
        self.assertLess(time.monotonic() - started, 1.0)
        self.assertEqual(self.answered, ["还没算完"])
        late.set_result(0.1)
        self.assertEqual([event["score"] for event in self.logged(desk, "speaker_late")], [0.1])
        broken = Future()
        broken.set_exception(speaker_check.CheckUnavailable("the program is not running"))
        self.scores.append(broken)
        with self.assertLogs("voice_desk", "WARNING"):
            for kind in ("paused", "done"):
                desk.on_turn_event(rules.TurnEvent(kind, "程序没了", "finished", speech_s=2.0, frames=(1,)))
        self.assertEqual(self.answered[-1], "程序没了")
        self.assertEqual([event["result"] for event in self.logged(desk)], ["no_score", "no_score"])

    def test_three_turns_by_others_end_the_call_without_a_word(self) -> None:
        desk = self.desk("enforce")
        for _ in range(3):
            self.assertIsNotNone(desk.conv)
            self.hear(desk, "是别人", 0.1)
        self.assertIsNone(desk.conv)
        self.assertEqual([event["reason"] for event in self.logged(desk, "conversation_end")], ["not_the_user"])
        self.assertNotIn("write", desk.speaker.calls)

    def test_an_answer_goes_on_after_somebody_else_cut_in(self) -> None:
        desk = self.desk("enforce")
        state, monitor = self.answering(desk), desk.monitor
        desk.on_barge_event(self.CUT_IN)
        self.assertEqual((desk.conv_state, desk.speaker.calls), ("listening", ["pause"]))
        desk.on_reply_done(1, 0, None, state)  # all was said just before the pause
        self.assertEqual(desk.conv_state, "listening")
        desk.held["done"] = None
        self.hear(desk, "你们看这个", 0.1)
        self.assertEqual((desk.conv_state, desk.speaker.calls), ("replying", ["pause", "resume"]))
        self.assertIs(desk.monitor, monitor)
        self.assertEqual((state["held"], state["interrupted"], self.answered, desk.conv["turn"]), (False, False, [], 0))

    def test_the_user_cuts_an_answer_off(self) -> None:
        desk = self.desk("enforce")
        state = self.answering(desk)
        desk.on_barge_event(self.CUT_IN)
        self.hear(desk, "换个话题", 0.6)
        self.assertEqual(desk.speaker.calls, ["pause", "stop"])
        self.assertEqual((state["interrupted"], desk.heard, self.answered, desk.conv["turn"]), (True, "前半句", ["换个话题"], 1))
        self.assertEqual([event["index"] for event in self.logged(desk)], [1])

    def test_a_goodbye_cut_by_somebody_else_goes_on(self) -> None:
        desk = self.desk("enforce")
        desk.phrases, ended = {phrase: b"\0\0" for phrase in rules.GOODBYE_PHRASES}, threading.Event()
        desk.say("goodbye", ended.set)
        desk.on_barge_event(self.CUT_IN)
        self.hear(desk, "你们看这个", 0.1)
        self.assertEqual((desk.conv_state, desk.speaker.calls[-1]), ("saying", "resume"))
        self.assertEqual(desk.saying["then"], ended.set)

    def test_hanging_up_while_an_answer_is_held(self) -> None:
        desk = self.desk("enforce")
        state = self.answering(desk)
        desk.on_barge_event(self.CUT_IN)
        desk.end_conversation("phone_lost")
        self.assertEqual((state["interrupted"], desk.held, desk.conv), (True, None, None))


if __name__ == "__main__":
    unittest.main()

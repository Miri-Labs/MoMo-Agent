"""Unit tests for the desk bench's turn-taking rules (`Tools/VoiceDesk/rules.py`).

No audio and no model: frames are integers and `transcribe` is a scripted function.
"""
from __future__ import annotations

from pathlib import Path
import random
import sys
import unittest

REPO_ROOT = Path(__file__).resolve().parents[2]
DESK_DIR = str(REPO_ROOT / "Tools/VoiceDesk")
if DESK_DIR not in sys.path:
    sys.path.insert(0, DESK_DIR)

import rules


def frames(seconds: float) -> int:
    return round(seconds / rules.FRAME_S)


class Feeder:
    """Feeds speech / silence stretches into a listener or monitor and collects the events."""

    def __init__(self, machine) -> None:
        self.machine = machine
        self.events: list = []
        self.count = 0

    def run(self, seconds: float, speech: bool) -> list:
        new = []
        for _ in range(frames(seconds)):
            self.count += 1
            new += self.machine.feed(self.count, speech)
        self.events += new
        return new

    def kinds(self) -> list[str]:
        return [event.kind for event in self.events]


class RequiredSilenceTests(unittest.TestCase):
    def test_a_complete_sentence_waits_the_minimum(self) -> None:
        self.assertEqual(rules.required_silence("今天星期几？"), (1.0, "finished"))
        self.assertEqual(rules.required_silence("What time is it now?"), (1.0, "finished"))

    def test_a_trailing_connective_waits_the_maximum(self) -> None:
        self.assertEqual(rules.required_silence("我想问一下那个……"), (3.0, "unfinished:那个"))
        self.assertEqual(rules.required_silence("I was reading it and"), (3.0, "unfinished:and"))

    def test_a_latin_tail_must_be_a_whole_word(self) -> None:
        self.assertEqual(rules.required_silence("please open the door")[1], "finished")  # "door" ends in "or"
        self.assertEqual(rules.required_silence("这个是 Mexico")[1], "finished")          # ends in "so"? no: "co"

    def test_one_token_counts_as_unfinished(self) -> None:
        self.assertEqual(rules.required_silence("好。"), (3.0, "unfinished:short"))

    def test_asking_for_time_holds_for_a_minute(self) -> None:
        self.assertEqual(rules.required_silence("嗯，我想一想。"), (60.0, "hold:我想一想"))
        self.assertEqual(rules.required_silence("Hold on"), (60.0, "hold:hold on"))

    def test_a_trailing_filler_does_not_end_the_turn(self) -> None:
        self.assertEqual(rules.required_silence("嘿， 某某我想一想， 呃。"), (60.0, "hold:我想一想"))
        self.assertEqual(rules.required_silence("我想问一下那个呃。"), (3.0, "unfinished:呃"))
        self.assertEqual(rules.required_silence("今天星期几啊？"), (1.0, "finished"))
        self.assertEqual(rules.required_silence("等一下，我看看，一公里是多少英里")[1], "finished")


class TurnModelTests(unittest.TestCase):
    def wait(self, text: str, finished: float | None) -> tuple[float, str]:
        return rules.required_silence(text, finished=finished)

    def test_the_voice_shortens_or_lengthens_the_wait(self) -> None:
        self.assertEqual(self.wait("今天星期几？", 0.95), (0.7, "finished:voice"))
        self.assertEqual(self.wait("今天星期几？", 0.5), (1.0, "finished"))
        self.assertEqual(self.wait("我觉得这个方案", 0.05), (2.0, "unfinished:voice"))

    def test_a_trailing_word_gives_way_only_to_a_voice_that_surely_ended(self) -> None:
        self.assertEqual(self.wait("我要那个。", 0.9), (1.0, "finished"))
        self.assertEqual(self.wait("我想问一下那个", 0.5), (3.0, "unfinished:那个"))

    def test_asking_for_time_holds_whatever_the_voice_says(self) -> None:
        self.assertEqual(self.wait("等一下。", 0.99), (60.0, "hold:等一下"))

    def test_the_listener_judges_the_voice_once_per_pause(self) -> None:
        heard: list[int] = []

        def sounds_finished(piece) -> float:
            heard.append(len(piece))
            return 0.9

        feed = Feeder(rules.TurnListener(
            lambda piece: "今天星期几", rules.EndpointConfig(vad_lag_s=0.1, pre_roll_s=0.3), sounds_finished))
        feed.run(1.0, True)
        done = feed.run(0.7, False)[-1]
        self.assertEqual((done.kind, done.reason, done.finished), ("done", "finished:voice", 0.9))
        self.assertEqual(len(heard), 1)


class PhrasePickerTests(unittest.TestCase):
    def test_every_phrase_is_used_and_none_twice_in_a_row(self) -> None:
        for seed in range(20):
            picker = rules.PhrasePicker(rules.WAIT_PHRASES, random.Random(seed))
            said = [picker.next() for _ in range(40)]
            self.assertEqual(set(said[:4]), set(rules.WAIT_PHRASES))
            self.assertTrue(all(first != second for first, second in zip(said, said[1:])))


class GreetingTests(unittest.TestCase):
    def test_every_hour_has_its_greeting(self) -> None:
        parts = {hour: rules.part_of_day(hour) for hour in range(24)}
        self.assertEqual({parts[h] for h in (23, 0, 4)}, {"night"})
        self.assertEqual([parts[h] for h in (5, 10, 11, 12, 13, 17, 18, 22)],
                         ["morning"] * 2 + ["noon"] * 2 + ["afternoon"] * 2 + ["evening"] * 2)
        self.assertEqual(set(parts.values()), set(rules.GREETINGS))

    def test_the_end_of_the_wake_word_is_not_a_request(self) -> None:
        for text in ("", "MoMo", "嗯", "某某。", "呃，MoMo"):
            self.assertTrue(rules.is_wake_tail(text), text)
        for text in ("在吗", "我想跟你聊件事", "what's up"):
            self.assertFalse(rules.is_wake_tail(text), text)


class TurnListenerTests(unittest.TestCase):
    def listener(self, texts: list[str], **config) -> tuple[rules.TurnListener, Feeder, list[int]]:
        seen: list[int] = []
        script = iter(texts)

        def transcribe(piece) -> str:
            seen.append(len(piece))
            return next(script)

        # The timings below assume these two; their defaults are tuned to the real detector.
        config = {"vad_lag_s": 0.1, "pre_roll_s": 0.3, **config}
        listener = rules.TurnListener(transcribe, rules.EndpointConfig(**config))
        return listener, Feeder(listener), seen

    def test_a_finished_sentence_ends_after_one_second_of_silence(self) -> None:
        _, feed, _ = self.listener(["今天星期几"])
        feed.run(0.5, False)
        feed.run(1.2, True)
        feed.run(0.88, False)
        self.assertEqual(feed.kinds(), ["speech_started", "paused"])
        done = feed.run(0.04, False)
        self.assertEqual([event.kind for event in done], ["done"])
        self.assertEqual((done[0].text, done[0].reason), ("今天星期几", "finished"))
        self.assertAlmostEqual(done[0].silence_s, 1.0, places=2)
        self.assertAlmostEqual(done[0].speech_s, 1.2, places=2)

    def test_the_turn_audio_starts_before_the_speech_flag_rose(self) -> None:
        _, feed, _ = self.listener(["今天星期几"])
        feed.run(1.0, False)
        feed.run(1.0, True)
        done = feed.run(1.0, False)[-1]
        self.assertEqual(done.frames[0], frames(1.0) - frames(0.3) + 1)

    def test_an_unfinished_sentence_waits_three_seconds_and_resuming_restarts_the_wait(self) -> None:
        _, feed, _ = self.listener(["我想问一下那个", "明天几点日出"])
        feed.run(1.0, True)
        feed.run(2.0, False)
        self.assertEqual(feed.kinds(), ["speech_started", "paused"])
        self.assertEqual(feed.events[-1].required_s, 3.0)
        feed.run(1.5, True)
        self.assertEqual(feed.kinds()[-1], "resumed")
        done = feed.run(1.0, False)
        self.assertEqual(done[-1].kind, "done")
        self.assertEqual(done[-1].text, "我想问一下那个明天几点日出")

    def test_a_long_pause_keeps_the_text_and_transcribes_only_the_new_audio(self) -> None:
        _, feed, seen = self.listener(["我想一想", "一公里等于多少英里"])
        feed.run(1.0, True)
        self.assertEqual(feed.run(5.0, False)[-1].reason, "hold:我想一想")
        feed.run(2.0, True)
        done = feed.run(1.0, False)[-1]
        self.assertEqual((done.kind, done.text), ("done", "我想一想一公里等于多少英里"))
        self.assertLess(seen[1], frames(2.5))

    def test_holding_gives_up_after_a_minute(self) -> None:
        _, feed, _ = self.listener(["等一下"])
        feed.run(1.0, True)
        feed.run(59.8, False)
        self.assertNotIn("done", feed.kinds())
        self.assertEqual(feed.run(0.2, False)[-1].reason, "hold:等一下")

    def test_sound_without_words_is_dropped_and_silence_ends_the_conversation(self) -> None:
        _, feed, _ = self.listener([""], no_speech_s=2.0)
        feed.run(0.4, True)
        self.assertEqual(feed.run(0.3, False)[-1].kind, "discarded")
        self.assertEqual(feed.run(2.0, False)[-1].kind, "no_speech")

    def test_a_seeded_listener_continues_the_interrupting_speech(self) -> None:
        listener, feed, seen = self.listener(["等等换个问题怎么煮米饭"])
        listener.seed(list(range(40)), in_speech=True, voice_s=0.6)
        feed.run(1.0, True)
        done = feed.run(1.0, False)[-1]
        self.assertEqual(done.kind, "done")
        self.assertEqual(seen[0], 40 + frames(1.0) + frames(0.2))


class BargeInTests(unittest.TestCase):
    def monitor(self, heard: str, spoken: str = "明天上午有小雨，出门记得带伞。") -> Feeder:
        return Feeder(rules.BargeInMonitor(lambda piece: heard, lambda: spoken))

    def test_a_cough_only_lowers_the_volume(self) -> None:
        feed = self.monitor("")
        feed.run(0.2, True)
        feed.run(0.4, False)
        self.assertEqual(feed.kinds(), ["duck", "unduck"])

    def test_real_words_pause_then_interrupt_and_hand_over_the_audio(self) -> None:
        feed = self.monitor("等等，换个问题")
        feed.run(0.5, True)
        self.assertEqual(feed.kinds(), ["duck", "pause"])
        feed.run(0.3, True)
        feed.run(0.3, False)
        self.assertEqual(feed.kinds(), ["duck", "pause", "interrupt"])
        interrupt = feed.events[-1]
        self.assertEqual(len(interrupt.frames), frames(1.1))
        self.assertFalse(interrupt.in_speech)

    def test_the_handed_over_audio_starts_before_the_speech_flag_rose(self) -> None:
        feed = self.monitor("等等换个问题怎么煮")
        feed.run(1.0, False)
        feed.run(1.5, True)
        interrupt = feed.events[-1]
        self.assertEqual((interrupt.kind, interrupt.frames[0]), ("interrupt", frames(1.0) - frames(0.3) + 1))

    def test_a_short_first_word_is_handed_over_with_what_follows(self) -> None:
        feed = self.monitor("等等换个问题怎么煮")
        feed.run(1.0, False)
        feed.run(0.4, True)
        feed.run(0.5, False)
        self.assertEqual(feed.kinds(), ["duck", "unduck"])
        self.assertTrue(feed.machine.judging)
        feed.run(1.5, True)
        self.assertEqual(feed.kinds()[2:], ["duck", "pause", "interrupt"])
        self.assertEqual(feed.events[-1].frames[0], frames(1.0) - frames(0.3) + 1)
        self.assertFalse(feed.machine.judging)

    def test_a_cough_long_before_the_words_is_not_handed_over(self) -> None:
        feed = self.monitor("等等换个问题怎么煮")
        feed.run(0.2, True)
        feed.run(2.0, False)
        feed.run(1.5, True)
        self.assertEqual(feed.events[-1].frames[0], frames(2.2) - frames(0.3) + 1)

    def test_someone_who_keeps_talking_interrupts_at_the_deadline(self) -> None:
        feed = self.monitor("等等换个问题怎么煮")
        feed.run(1.5, True)
        self.assertEqual(feed.kinds(), ["duck", "pause", "interrupt"])
        self.assertTrue(feed.events[-1].in_speech)

    def test_the_assistants_own_sentence_is_an_echo(self) -> None:
        feed = self.monitor("明天上午有小雨出门")
        feed.run(1.5, True)
        self.assertEqual(feed.kinds(), ["duck", "pause", "resume"])
        self.assertEqual(feed.events[-1].reason, "echo")
        feed.run(1.0, True)   # the echo goes on: stay quiet about it
        self.assertEqual(feed.kinds(), ["duck", "pause", "resume"])
        feed.run(0.4, False)
        feed.run(0.1, True)
        self.assertEqual(feed.kinds()[-1], "duck")

    def test_a_long_hum_resumes(self) -> None:
        feed = self.monitor("嗯")
        feed.run(0.7, True)
        feed.run(0.3, False)
        self.assertEqual(feed.kinds(), ["duck", "pause", "resume"])
        self.assertEqual(feed.events[-1].reason, "backchannel")

    def test_showing_that_one_listens_does_not_interrupt(self) -> None:
        for heard in ("嗯嗯，对，是的", "原来是这样", "Yeah, okay."):
            self.assertTrue(rules.is_backchannel(heard), heard)
        for heard in ("好了好了", "对了，明天呢", "不对", "可以了", ""):
            self.assertFalse(rules.is_backchannel(heard), heard)
        feed = self.monitor("对对，是的")
        feed.run(0.8, True)
        feed.run(0.3, False)
        self.assertEqual((feed.events[-1].kind, feed.events[-1].reason), ("resume", "backchannel"))

    def test_a_lone_stop_interrupts(self) -> None:
        feed = self.monitor("停。")
        feed.run(0.6, True)
        feed.run(0.3, False)
        self.assertEqual(feed.kinds()[-1], "interrupt")

    def test_echo_needs_most_of_the_words_to_match(self) -> None:
        self.assertTrue(rules.is_echo("明天上午有小雨", "好，我查了一下，明天上午有小雨，出门记得带伞。"))
        self.assertFalse(rules.is_echo("等等明天不用带伞", "好，我查了一下，明天上午有小雨，出门记得带伞。"))
        self.assertFalse(rules.is_echo("等等", ""))

    def test_scattered_words_of_a_long_answer_are_not_an_echo(self) -> None:
        soup = "挑半只或一整只老母鸡，剁块，冷水下锅，放姜片和一点料酒，煮开撇掉浮沫。"
        self.assertFalse(rules.is_echo("等一下。", soup))
        self.assertFalse(rules.is_echo("等一下。", "好，我查了一下，明天有小雨。"))
        self.assertFalse(rules.is_echo("不用放姜了，换一个", soup))
        self.assertTrue(rules.is_echo("冷水下锅", soup))
        self.assertTrue(rules.is_echo("剁块冷水下锅放酱片", soup))


if __name__ == "__main__":
    unittest.main()

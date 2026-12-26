"""Unit tests for the earphone voice assistant speech output (`voice_tts.py`).

No synthesis model is loaded: a small scripted worker process and in-memory fakes stand in.
"""
from __future__ import annotations

import io
import json
from pathlib import Path
import sys
import tempfile
import threading
import unittest
import wave

REPO_ROOT = Path(__file__).resolve().parents[2]
RUNTIME_DIR = str(REPO_ROOT / "Apps/MacApp/Runtime")
if RUNTIME_DIR not in sys.path:
    sys.path.insert(0, RUNTIME_DIR)

import voice_dialogue as vd
import voice_tts as vt

# A worker that follows the protocol without any model: every clause becomes `chunks`
# pieces of 100 ms of silence at 16 kHz. Text "boom" reports an error, "stall" never answers.
FAKE_WORKER = r"""
import json, sys, time
out = sys.stdout.buffer
def send(header, payload=b""):
    out.write(json.dumps({**header, "bytes": len(payload)}).encode() + b"\n" + payload)
    out.flush()
mode = sys.argv[1]
if mode == "not-ready":
    send({"type": "error", "message": "no model"})
    sys.exit(1)
send({"type": "ready", "sample_rate": 16000, "engine": "fake", "voice": "test"})
cancelled = 0
for line in sys.stdin:
    command = json.loads(line)
    if command["type"] == "cancel":
        cancelled = max(cancelled, command["id"])
        continue
    if command["text"] == "boom":
        send({"type": "error", "id": command["id"], "message": "synthesis broke"})
        continue
    if command["text"] == "stall":
        continue
    if mode == "stale":
        send({"type": "audio", "id": command["id"] - 1}, b"\x07\x07")
    for _ in range(3):
        send({"type": "audio", "id": command["id"]}, b"\x00\x00" * 1600)
    send({"type": "done", "id": command["id"], "cancelled": command["id"] <= cancelled})
"""


def _worker(mode: str = "ok", **options: object) -> vt.WorkerSpeechEngine:
    return vt.WorkerSpeechEngine([sys.executable, "-B", "-c", FAKE_WORKER, mode], **options)


class FakeSession:
    """Yields scripted dialogue events; records interrupts and what `ask` was given."""

    def __init__(self, events: list[object], *, fail: bool = False) -> None:
        self.events = events
        self.fail = fail
        self.interrupts = 0
        self.asked: list[tuple[str, str | None]] = []

    def ask(self, text: str, *, heard_text: str | None = None):
        self.asked.append((text, heard_text))
        if self.fail:
            raise vd.DialogueUnavailable("gone")
        yield from self.events

    def interrupt(self) -> None:
        self.interrupts += 1


class FakeEngine:
    """Each clause is `pieces` chunks of `piece_s` seconds; `on_piece` runs before each chunk."""

    sample_rate = 16000

    def __init__(self, *, pieces: int = 2, piece_s: float = 0.5, fail_on: str | None = None, on_piece=None) -> None:
        self.pieces = pieces
        self.piece_s = piece_s
        self.fail_on = fail_on
        self.on_piece = on_piece
        self.spoken: list[str] = []
        self.cancels = 0

    def start(self) -> None:
        pass

    def speak(self, text: str):
        self.spoken.append(text)
        if text == self.fail_on:
            raise vt.SpeechUnavailable("engine died")
        for _ in range(self.pieces):
            if self.on_piece is not None:
                self.on_piece()
            yield b"\x00\x00" * int(self.sample_rate * self.piece_s)

    def cancel(self) -> None:
        self.cancels += 1

    def close(self) -> None:
        pass


def _clause(text: str, index: int) -> vd.Clause:
    return vd.Clause(text, index, 0.1 * (index + 1))


class ProtocolTests(unittest.TestCase):
    def test_round_trip_keeps_header_and_payload(self) -> None:
        stream = io.BytesIO()
        vt.write_message(stream, {"type": "audio", "id": 4}, b"\x01\x02\x03\x04")
        vt.write_message(stream, {"type": "done", "id": 4, "note": "好"})
        stream.seek(0)
        self.assertEqual(vt.read_message(stream), ({"type": "audio", "id": 4, "bytes": 4}, b"\x01\x02\x03\x04"))
        self.assertEqual(vt.read_message(stream), ({"type": "done", "id": 4, "note": "好", "bytes": 0}, b""))
        self.assertIsNone(vt.read_message(stream))

    def test_truncated_payload_is_an_error(self) -> None:
        stream = io.BytesIO(b'{"type": "audio", "id": 1, "bytes": 10}\nabc')
        with self.assertRaises(ValueError):
            vt.read_message(stream)

    def test_payload_containing_newlines_is_not_split(self) -> None:
        stream = io.BytesIO()
        vt.write_message(stream, {"type": "audio", "id": 1}, b"\n\n{\n")
        vt.write_message(stream, {"type": "done", "id": 1})
        stream.seek(0)
        self.assertEqual(vt.read_message(stream)[1], b"\n\n{\n")
        self.assertEqual(vt.read_message(stream)[0]["type"], "done")


class VoicePackTests(unittest.TestCase):
    def test_preset_pack_builds_worker_command(self) -> None:
        pack = vt.VoicePack(name="v", speaker="Vivian", language="chinese")
        command = vt.build_worker_command(Path("/env/bin/python"), pack, script=Path("/w/worker.py"))
        self.assertEqual(
            command,
            ["/env/bin/python", "-B", "/w/worker.py", "--mode", "preset", "--speaker", "Vivian", "--language", "chinese"],
        )

    def test_clone_pack_resolves_reference_next_to_the_file(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            pack_file = Path(folder) / "my-voice" / "voice.json"
            pack_file.parent.mkdir()
            pack_file.write_text(
                json.dumps({"mode": "clone", "reference_audio": "ref.wav", "reference_text": "你好", "source": "mine"}),
                encoding="utf-8",
            )
            pack = vt.VoicePack.load(pack_file)
        self.assertEqual(pack.name, "my-voice")
        self.assertEqual(pack.reference_audio.name, "ref.wav")
        self.assertTrue(pack.reference_audio.is_absolute())
        arguments = pack.worker_arguments()
        self.assertEqual(arguments[:2], ["--mode", "clone"])
        self.assertEqual(arguments[-2:], ["--reference-text", "你好"])

    def test_engine_options_become_worker_arguments(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            pack_file = Path(folder) / "voice.json"
            pack_file.write_text(
                json.dumps({"engine": "gpt-sovits", "mode": "clone", "reference_audio": "ref.wav", "reference_text": "你好",
                            "engine_options": {"version": "v2", "device": "cpu"}}),
                encoding="utf-8",
            )
            command = vt.build_worker_command(Path("python"), vt.VoicePack.load(pack_file))
        self.assertTrue(command[2].endswith("gpt_sovits_worker.py"))
        self.assertEqual(command[-4:], ["--version", "v2", "--device", "cpu"])

    def test_trained_pack_needs_a_model_and_no_reference(self) -> None:
        pack = vt.VoicePack(name="v", mode="trained", language="chinese", engine_options={"model": "/m"})
        command = vt.build_worker_command(Path("python"), pack)
        self.assertTrue(command[2].endswith("qwen3_tts_worker.py"))
        self.assertEqual(command[3:], ["--mode", "trained", "--language", "chinese", "--model", "/m"])
        with self.assertRaises(ValueError):
            vt.VoicePack(name="v", mode="trained")

    def test_incomplete_packs_are_rejected(self) -> None:
        with self.assertRaises(ValueError):
            vt.VoicePack(name="v")
        with self.assertRaises(ValueError):
            vt.VoicePack(name="v", mode="clone", reference_text="只有文字")
        with self.assertRaises(ValueError):
            vt.VoicePack(name="v", mode="described", speaker="x")

    def test_unknown_engine_has_no_default_worker(self) -> None:
        pack = vt.VoicePack(name="v", engine="other-engine", speaker="x")
        with self.assertRaises(ValueError):
            vt.build_worker_command(Path("python"), pack)


class WorkerSpeechEngineTests(unittest.TestCase):
    def test_speaks_clauses_in_order(self) -> None:
        engine = _worker()
        engine.start()
        try:
            self.assertEqual(engine.sample_rate, 16000)
            self.assertEqual(engine.description["engine"], "fake")
            first = list(engine.speak("第一句"))
            second = list(engine.speak("第二句"))
        finally:
            engine.close()
        self.assertEqual([len(piece) for piece in first], [3200, 3200, 3200])
        self.assertEqual(len(second), 3)

    def test_ignores_audio_left_over_from_an_earlier_clause(self) -> None:
        engine = _worker("stale")
        engine.start()
        try:
            pieces = list(engine.speak("一句"))
        finally:
            engine.close()
        self.assertEqual(len(pieces), 3)
        self.assertNotIn(b"\x07\x07", pieces)

    def test_abandoned_clause_does_not_leak_into_the_next(self) -> None:
        engine = _worker()
        engine.start()
        try:
            stream = engine.speak("被打断的一句")
            next(stream)
            engine.cancel()
            pieces = list(engine.speak("下一句"))
        finally:
            engine.close()
        self.assertEqual(len(pieces), 3)

    def test_worker_error_is_raised(self) -> None:
        engine = _worker()
        engine.start()
        try:
            with self.assertRaisesRegex(vt.SpeechUnavailable, "synthesis broke"):
                list(engine.speak("boom"))
            self.assertEqual(len(list(engine.speak("还能接着说"))), 3)
        finally:
            engine.close()

    def test_silent_worker_times_out(self) -> None:
        engine = _worker(chunk_timeout_s=0.3)
        engine.start()
        try:
            with self.assertRaises(vt.SpeechUnavailable):
                list(engine.speak("stall"))
        finally:
            engine.close()

    def test_worker_that_never_becomes_ready(self) -> None:
        engine = _worker("not-ready")
        with self.assertRaisesRegex(vt.SpeechUnavailable, "no model"):
            engine.start()
        self.assertFalse(engine.alive)

    def test_missing_program_is_reported(self) -> None:
        engine = vt.WorkerSpeechEngine(["/nonexistent/python-for-voice-tts"])
        with self.assertRaises(vt.SpeechUnavailable):
            engine.start()

    def test_speaking_after_close_is_reported(self) -> None:
        engine = _worker()
        engine.start()
        engine.close()
        with self.assertRaises(vt.SpeechUnavailable):
            list(engine.speak("太晚了"))

    def test_worker_log_receives_stderr(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            log = Path(folder) / "logs" / "worker.log"
            engine = vt.WorkerSpeechEngine(
                [sys.executable, "-B", "-c", "import sys; sys.stderr.write('loading\\n'); sys.stderr.flush()\n" + FAKE_WORKER, "ok"],
                log_path=log,
            )
            engine.start()
            engine.close()
            self.assertIn("loading", log.read_text())


class SpokenReplyTests(unittest.TestCase):
    def test_audio_follows_each_clause(self) -> None:
        session = FakeSession(
            [_clause("好的，", 0), vd.ToolStarted("WebSearch", 0.3), _clause("我查到了。", 1), vd.TurnFinished("好的，我查到了。")]
        )
        engine = FakeEngine()
        events = list(vt.SpokenReply(session, engine).run("帮我查一下", heard_text="上一句只听到一半"))
        kinds = [type(event).__name__ for event in events]
        self.assertEqual(
            kinds,
            ["Clause", "AudioChunk", "AudioChunk", "ToolStarted", "Clause", "AudioChunk", "AudioChunk", "ReplyFinished"],
        )
        self.assertEqual(session.asked, [("帮我查一下", "上一句只听到一半")])
        self.assertEqual(engine.spoken, ["好的，", "我查到了。"])
        self.assertEqual([event.clause_index for event in events if isinstance(event, vt.AudioChunk)], [0, 0, 1, 1])
        finished = events[-1]
        self.assertEqual(finished.turn.text, "好的，我查到了。")
        self.assertAlmostEqual(finished.audio_s, 2.0)
        self.assertEqual([clause.audio_s for clause in finished.clauses], [1.0, 1.0])
        self.assertIsNotNone(finished.first_audio_s)
        self.assertFalse(finished.interrupted)
        self.assertIsNone(finished.speech_error)

    def test_interrupt_stops_speech_and_the_model(self) -> None:
        session = FakeSession([_clause("第一句话，", 0), _clause("第二句话。", 1), vd.TurnFinished("第一句话，", interrupted=True)])
        engine = FakeEngine(pieces=4)
        reply = vt.SpokenReply(session, engine)
        chunks = []
        for event in reply.run("说点什么"):
            if isinstance(event, vt.AudioChunk):
                chunks.append(event)
                if len(chunks) == 2:
                    reply.interrupt()
            elif isinstance(event, vt.ReplyFinished):
                finished = event
        self.assertEqual(len(chunks), 2)
        self.assertEqual(engine.spoken, ["第一句话，"])
        self.assertGreaterEqual(engine.cancels, 1)
        self.assertEqual(session.interrupts, 1)
        self.assertTrue(finished.interrupted)
        self.assertEqual([clause.audio_s for clause in finished.clauses], [1.0, 0.0])

    def test_interrupt_from_another_thread(self) -> None:
        session = FakeSession([_clause("很长的一句话，", 0), vd.TurnFinished("很长的一句话，", interrupted=True)])
        gate = threading.Event()
        engine = FakeEngine(pieces=50, on_piece=lambda: gate.wait(0.02))
        reply = vt.SpokenReply(session, engine)
        seen = 0
        for event in reply.run("说"):
            if isinstance(event, vt.AudioChunk):
                seen += 1
                if seen == 3:
                    threading.Thread(target=reply.interrupt).start()
            elif isinstance(event, vt.ReplyFinished):
                finished = event
        self.assertLess(seen, 50)
        self.assertTrue(finished.interrupted)

    def test_heard_text_follows_playback_time(self) -> None:
        session = FakeSession([_clause("一二三四五六七八九十", 0), _clause("甲乙丙丁", 1), vd.TurnFinished("x")])
        reply = vt.SpokenReply(session, FakeEngine())
        list(reply.run("说"))
        self.assertEqual(reply.heard_text(0.0), "")
        self.assertEqual(reply.heard_text(0.5), "一二三四五")
        self.assertEqual(reply.heard_text(1.0), "一二三四五六七八九十")
        self.assertEqual(reply.heard_text(1.5), "一二三四五六七八九十甲乙")
        self.assertEqual(reply.heard_text(99.0), "一二三四五六七八九十甲乙丙丁")
        self.assertEqual(reply.heard_text(-1.0), "")

    def test_heard_text_does_not_split_an_english_word(self) -> None:
        session = FakeSession([_clause("简单说，attention 就是加权", 0), vd.TurnFinished("x")])
        reply = vt.SpokenReply(session, FakeEngine())
        list(reply.run("说"))
        self.assertEqual(reply.heard_text(0.5), "简单说，")
        self.assertEqual(reply.heard_text(0.8), "简单说，attention ")

    def test_engine_failure_keeps_the_text_and_reports_the_reason(self) -> None:
        session = FakeSession([_clause("第一句，", 0), _clause("第二句。", 1), vd.TurnFinished("第一句，第二句。")])
        engine = FakeEngine(fail_on="第一句，")
        events = list(vt.SpokenReply(session, engine).run("说"))
        finished = events[-1]
        self.assertEqual([type(event).__name__ for event in events], ["Clause", "Clause", "ReplyFinished"])
        self.assertEqual(engine.spoken, ["第一句，"])
        self.assertEqual(finished.speech_error, "engine died")
        self.assertEqual(finished.turn.text, "第一句，第二句。")
        self.assertIsNone(finished.first_audio_s)

    def test_dialogue_failure_still_ends_with_a_final_event(self) -> None:
        events = list(vt.SpokenReply(FakeSession([], fail=True), FakeEngine()).run("说"))
        self.assertEqual(len(events), 1)
        self.assertTrue(events[0].turn.is_error)

    def test_reply_through_a_real_worker_process(self) -> None:
        session = FakeSession([_clause("你好，", 0), _clause("我在。", 1), vd.TurnFinished("你好，我在。")])
        engine = _worker()
        engine.start()
        try:
            events = list(vt.SpokenReply(session, engine).run("嘿"))
        finally:
            engine.close()
        chunks = [event for event in events if isinstance(event, vt.AudioChunk)]
        self.assertEqual(len(chunks), 6)
        self.assertAlmostEqual(events[-1].audio_s, 0.6)
        self.assertAlmostEqual(chunks[0].duration_s, 0.1)


class SinkTests(unittest.TestCase):
    def test_wav_sink_writes_playable_file(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "turns" / "turn00.wav"
            sink = vt.WavSink(path, 24000)
            sink.write(b"\x00\x00" * 12000)
            sink.write(b"\x01\x00" * 12000)
            sink.close()
            with wave.open(str(path), "rb") as audio:
                self.assertEqual((audio.getnchannels(), audio.getsampwidth(), audio.getframerate()), (1, 2, 24000))
                self.assertEqual(audio.getnframes(), 24000)

    def test_player_sink_estimates_playback_and_stops(self) -> None:
        now = [100.0]
        started: list[list[str]] = []

        class FakePlayer:
            def __init__(self, command, **_: object) -> None:
                started.append(list(command))
                self.stdin = io.BytesIO()
                self.killed = False

            def kill(self) -> None:
                self.killed = True

            def wait(self, timeout: float | None = None) -> int:
                return 0

        sink = vt.PlayerSink(["python", "play.py"], 16000, clock=lambda: now[0], popen=FakePlayer)
        self.assertEqual(sink.played_s(), 0.0)
        sink.write(b"\x00\x00" * 16000)
        sink.write(b"\x00\x00" * 16000)
        self.assertEqual(started, [["python", "play.py", "--rate", "16000"]])
        now[0] += 0.75
        self.assertAlmostEqual(sink.played_s(), 0.75)
        now[0] += 10
        self.assertAlmostEqual(sink.played_s(), 2.0)
        sink.stop()
        sink.write(b"\x00\x00" * 8000)
        self.assertEqual(len(started), 2)
        self.assertAlmostEqual(sink.played_s(), 0.0)
        sink.close()


if __name__ == "__main__":
    unittest.main()

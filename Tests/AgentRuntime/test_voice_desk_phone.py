"""The desk bench's phone link (`Tools/VoiceDesk/phone.py`), with a socket standing in for the phone."""
from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import queue
import socket
import sys
import tempfile
import time
import unittest

REPO_ROOT = Path(__file__).resolve().parents[2]
DESK_DIR = str(REPO_ROOT / "Tools/VoiceDesk")
if DESK_DIR not in sys.path:
    sys.path.insert(0, DESK_DIR)

if importlib.util.find_spec("numpy") is None:
    raise unittest.SkipTest("needs the bench's environment")

import audio
import phone


class PhoneLinkTests(unittest.TestCase):
    def setUp(self) -> None:
        self.commands: queue.Queue[dict] = queue.Queue()
        self.source = phone.PhoneSource("127.0.0.1", 0, "secret", on_command=self.commands.put)
        self.source.rate = 32_000
        self.source.ready.set()
        self.addCleanup(self.source.close)

    def dial(self, token: str = "secret") -> socket.socket:
        connection = socket.create_connection(self.source.address, timeout=3)
        self.addCleanup(connection.close)
        connection.sendall(phone.pack_message(b"H", {"token": token}))
        return connection

    def receive(self, connection: socket.socket) -> tuple[bytes, bytes]:
        while True:
            kind, payload = phone.read_message(connection)
            if kind != b"P":
                return kind, payload

    def talk(self) -> socket.socket:
        connection = self.dial()
        self.assertEqual(self.receive(connection), (b"R", b'{"rate": 32000}'))
        self.assertEqual(self.commands.get(timeout=3), {"cmd": "wake"})
        return connection

    def test_a_call_wakes_the_bench_and_delivers_whole_frames(self) -> None:
        connection = self.talk()
        half = audio.FRAME_SAMPLES  # bytes: half a frame
        for _ in range(3):
            connection.sendall(phone.pack_message(b"A", b"\x00\x40" * (half // 2)))
        connection.sendall(phone.pack_message(b"A", b"\x00\x40" * (half // 2)))
        frames = [frame for _, frame in zip(range(4), self.source.frames()) if frame is not None]
        self.assertEqual([len(frame) for frame in frames], [audio.FRAME_SAMPLES] * 2)
        self.assertEqual(float(frames[0][0]), 0.5)

    def test_a_wrong_token_is_refused(self) -> None:
        with self.assertRaises(OSError):
            self.receive(self.dial("guess"))
        self.assertTrue(self.commands.empty())

    def test_checks_are_logged_once_an_hour_and_a_broken_hello_at_once(self) -> None:
        for _ in range(3):
            socket.create_connection(self.source.address, timeout=3).close()
        deadline = time.monotonic() + 3
        while self.source._checks < 3 and time.monotonic() < deadline:
            time.sleep(0.01)
        with self.assertNoLogs(phone.LOGGER):
            self.source._log_checks(time.monotonic())
        with self.assertLogs(phone.LOGGER, "INFO") as logs:
            self.source._log_checks(time.monotonic() + phone.CHECK_LOG_S)
        self.assertEqual([record.getMessage() for record in logs.records],
                         ["3 connections in the last hour hung up without a word"])
        with self.assertNoLogs(phone.LOGGER):
            self.source._log_checks(time.monotonic() + 2 * phone.CHECK_LOG_S)
        with self.assertLogs(phone.LOGGER, "WARNING") as logs:
            connection = socket.create_connection(self.source.address, timeout=3)
            connection.sendall(b"H\x00")
            connection.close()
            deadline = time.monotonic() + 3
            while not logs.records and time.monotonic() < deadline:
                time.sleep(0.01)
        self.assertEqual(logs.records[0].getMessage(), "phone hello failed: closed")

    def test_a_second_phone_is_told_the_bench_is_busy(self) -> None:
        self.talk()
        kind, payload = self.receive(self.dial())
        self.assertEqual((kind, json.loads(payload)), (b"E", {"reason": "busy"}))
        self.assertTrue(self.commands.empty())

    def test_a_lost_phone_hangs_up_and_the_next_call_works(self) -> None:
        self.talk().close()
        self.assertEqual(self.commands.get(timeout=3), {"cmd": "hang_up"})
        self.source.ready.set()
        self.talk()

    def test_ending_tells_the_phone_and_is_not_a_lost_call(self) -> None:
        connection = self.talk()
        self.source.end("said_goodbye")
        kind, payload = self.receive(connection)
        self.assertEqual((kind, json.loads(payload)), (b"E", {"reason": "said_goodbye", "chime": True}))
        connection.close()
        time.sleep(0.1)
        self.assertTrue(self.commands.empty())

    def test_only_a_tailnet_or_loopback_address_is_listened_on(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            config = Path(folder) / "link.json"
            for host in ("0.0.0.0", "192.168.1.5", "::"):
                config.write_text(json.dumps({"host": host, "port": 0, "token": "secret"}))
                with self.assertRaisesRegex(ValueError, "tailnet"):
                    phone.PhoneSource.from_config(config, on_command=self.commands.put)
            config.write_text(json.dumps({"host": "127.0.0.1", "port": 0, "token": "secret"}))
            phone.PhoneSource.from_config(config, on_command=self.commands.put).close()


class Recorder:
    """Takes what the speaker sends."""

    def __init__(self) -> None:
        self.sent: list[tuple[bytes, bytes | dict]] = []

    def send(self, kind: bytes, payload: bytes | dict = b"") -> bool:
        self.sent.append((kind, payload))
        return True

    def seconds(self, rate: int) -> float:
        return sum(len(payload) for kind, payload in self.sent if kind == b"A") / 2 / rate


class PhoneSpeakerTests(unittest.TestCase):
    RATE = 32_000

    def setUp(self) -> None:
        self.link = Recorder()
        self.speaker = phone.PhoneSpeaker(self.RATE, self.link)
        self.speaker.close()  # no clock of its own; the tests move time
        self.speaker._ticker.join()
        self.speaker.begin()

    def test_speech_is_sent_just_ahead_and_counted_when_its_time_has_come(self) -> None:
        self.speaker.write(b"\x01\x00" * self.RATE * 2)
        self.speaker._advance(0.02)
        self.assertAlmostEqual(self.link.seconds(self.RATE), phone.LEAD_S, places=2)
        self.assertEqual(self.speaker.played_s(), 0)
        self.speaker._advance(0.3)
        self.assertAlmostEqual(self.speaker.played_s(), 0.3)
        self.assertAlmostEqual(self.link.seconds(self.RATE), 0.3 + phone.LEAD_S, places=2)
        self.assertAlmostEqual(self.speaker.pending_s(), 1.7)

    def test_a_pause_holds_the_count_and_a_stop_drops_the_rest(self) -> None:
        self.speaker.write(b"\x01\x00" * self.RATE * 2)
        self.speaker._advance(0.02)
        self.speaker._advance(0.2)
        self.speaker.pause()
        self.speaker._advance(5)
        self.assertAlmostEqual(self.speaker.played_s(), 0.2)
        self.speaker.stop()
        self.speaker._advance(5)
        self.assertAlmostEqual(self.speaker.played_s(), 0.2)
        self.assertEqual(self.speaker.pending_s(), 0)
        self.assertEqual([body["do"] for kind, body in self.link.sent if kind == b"C"], ["stop", "pause", "stop"])


if __name__ == "__main__":
    unittest.main()

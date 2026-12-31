"""The phone as the bench's microphone and speaker.

The phone hears the wake word itself, then opens one TCP connection to this Mac and sends
microphone frames until the conversation ends; the bench answers with speech and controls on
the same connection. Between conversations nothing is connected and nothing is sent.

Every message is one type byte, a 4-byte big-endian length, and the payload:

    phone -> Mac   H  {"token": ...}, first and only once
                   A  16 kHz mono int16 PCM
    Mac -> phone   R  {"rate": samples per second of the speech}, the conversation is on
                   A  mono int16 PCM at that rate
                   C  {"do": "volume" | "pause" | "resume" | "stop", "volume": 0..1}
                   P  empty, once a second, so that the phone notices a dead link
                   E  {"reason": ..., "chime": whether the phone should play its end tone},
                      the conversation is over
"""
from __future__ import annotations

from collections.abc import Callable, Iterator
import hmac
import ipaddress
import json
import logging
from pathlib import Path
import queue
import socket
import struct
import threading
import time

import numpy as np

import audio

LOGGER = logging.getLogger("voice_desk.phone")
HEADER = struct.Struct(">cI")
MAX_PAYLOAD = 1 << 20
HELLO_TIMEOUT_S = 5.0
SILENT_LINK_S = 10.0   # the phone sends 50 frames a second; nothing at all for this long is a lost link
TAILNET = ipaddress.ip_network("100.64.0.0/10")
CHECK_LOG_S = 3600.0
LEAD_S = 0.4           # speech sent ahead of its time, to ride out the network


def read_exactly(connection: socket.socket, count: int) -> bytes:
    data = bytearray()
    while len(data) < count:
        chunk = connection.recv(count - len(data))
        if not chunk:
            raise ConnectionError("closed")
        data.extend(chunk)
    return bytes(data)


def read_message(connection: socket.socket) -> tuple[bytes, bytes]:
    kind, length = HEADER.unpack(read_exactly(connection, HEADER.size))
    if length > MAX_PAYLOAD:
        raise ConnectionError("message too long")
    return kind, read_exactly(connection, length)


def pack_message(kind: bytes, payload: bytes | dict = b"") -> bytes:
    if isinstance(payload, dict):
        payload = json.dumps(payload).encode()
    return HEADER.pack(kind, len(payload)) + payload


class PhoneSource:
    """Yields the phone's frames during a conversation and None now and then between them.

    `on_command` gets `{"cmd": "wake"}` when the phone opens a conversation and
    `{"cmd": "hang_up"}` when its connection is lost. One phone at a time.
    """

    def __init__(self, host: str, port: int, token: str, *, on_command: Callable[[dict], None]) -> None:
        if not token:
            raise ValueError("the phone link needs a token")
        self.dropped = 0
        self.description = {"name": "phone", "device_rate": audio.SAMPLE_RATE}
        self.rate = 0                       # of the speech; set once the voice is loaded
        self.ready = threading.Event()      # the bench is waiting for a wake
        self._token = token.encode()
        self._on_command = on_command
        self._frames: queue.Queue[np.ndarray] = queue.Queue()
        self._connection: socket.socket | None = None
        self._checks = 0                    # connections hung up without a word, since `_checks_since`
        self._checks_since = 0.0
        self._lock = threading.Lock()       # guards `_connection` and the checks
        self._send_lock = threading.Lock()  # keeps messages whole
        self._server = socket.create_server((host, port))
        self.address = self._server.getsockname()
        threading.Thread(target=self._accept, name="voice-desk-phone", daemon=True).start()
        threading.Thread(target=self._ping, name="voice-desk-phone-ping", daemon=True).start()

    @classmethod
    def from_config(cls, path: Path, *, on_command: Callable[[dict], None]) -> PhoneSource:
        """The same file the phone has: {"host": this Mac's tailnet address, "port", "token"}."""
        config = json.loads(path.expanduser().read_text(encoding="utf-8"))
        address = ipaddress.ip_address(config["host"])
        # The link is not encrypted by itself; the tailnet is what protects it.
        if not (address in TAILNET or address.is_loopback):
            raise ValueError(f"{path}: host must be this Mac's tailnet address (100.64.0.0/10), not {address}")
        return cls(config["host"], int(config["port"]), config["token"], on_command=on_command)

    def frames(self) -> Iterator[np.ndarray | None]:
        while True:
            try:
                yield self._frames.get(timeout=0.1)
            except queue.Empty:
                yield None

    def send(self, kind: bytes, payload: bytes | dict = b"") -> bool:
        with self._lock:
            connection = self._connection
        if connection is None:
            return False
        try:
            with self._send_lock:
                connection.sendall(pack_message(kind, payload))
            return True
        except OSError:
            self._drop(connection)
            return False

    def end(self, reason: str, *, chime: bool = True) -> None:
        """Tell the phone the conversation is over, then hang up."""
        with self._lock:
            connection, self._connection = self._connection, None
        if connection is None:
            return
        try:
            with self._send_lock:
                connection.sendall(pack_message(b"E", {"reason": reason, "chime": chime}))
            connection.shutdown(socket.SHUT_WR)  # the reader closes it once the phone has hung up too
        except OSError:
            pass

    def notify(self, event: str) -> None:
        """Only scripted sources react to bench events."""

    def close(self) -> None:
        self.end("stopped")
        self._server.close()

    def _accept(self) -> None:
        while True:
            try:
                connection, _ = self._server.accept()
            except OSError:
                return
            threading.Thread(target=self._serve, args=(connection,), daemon=True).start()

    def _serve(self, connection: socket.socket) -> None:
        with connection:
            try:
                connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                connection.settimeout(HELLO_TIMEOUT_S)
                if not connection.recv(1, socket.MSG_PEEK):
                    self._count_check()
                    return
                kind, payload = read_message(connection)
                if kind != b"H" or not hmac.compare_digest(str(json.loads(payload)["token"]).encode(), self._token):
                    LOGGER.warning("a connection without the right token was refused")
                    return
                connection.settimeout(SILENT_LINK_S)
                with self._lock:
                    free = self.ready.is_set() and self._connection is None
                    if free:
                        self.ready.clear()
                        self._connection = connection
                if not free:
                    connection.sendall(pack_message(b"E", {"reason": "busy"}))
                    return
            except (OSError, ValueError, KeyError, TypeError) as exc:
                LOGGER.warning("phone hello failed: %s", exc)
                return
            self.send(b"R", {"rate": self.rate})
            self._on_command({"cmd": "wake"})
            pending = b""
            try:
                while True:
                    kind, payload = read_message(connection)
                    if kind != b"A" or self._connection is not connection:
                        continue
                    pending += payload
                    size = audio.FRAME_SAMPLES * 2
                    while len(pending) >= size:
                        self._frames.put(np.frombuffer(pending[:size], "<i2").astype(np.float32) / 32768)
                        pending = pending[size:]
            except OSError as exc:
                if self._drop(connection):
                    LOGGER.warning("phone lost: %s", exc)

    def _count_check(self) -> None:
        """Between conversations the phone connects and hangs up again, to see that this Mac is there."""
        with self._lock:
            if not self._checks:
                self._checks_since = time.monotonic()
            self._checks += 1

    def _log_checks(self, now: float) -> None:
        with self._lock:
            if not self._checks or now - self._checks_since < CHECK_LOG_S:
                return
            checks, self._checks = self._checks, 0
        LOGGER.info("%d connections in the last hour hung up without a word", checks)

    def _drop(self, connection: socket.socket) -> bool:
        """Forget a broken connection. True for the caller that found it broken first."""
        with self._lock:
            if self._connection is not connection:
                return False
            self._connection = None
        try:
            connection.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        self._on_command({"cmd": "hang_up"})
        return True

    def _ping(self) -> None:
        while True:
            time.sleep(1.0)
            self.send(b"P")
            self._log_checks(time.monotonic())


class PhoneSpeaker(audio.Speaker):
    """Sends speech to the phone in step with real time.

    The phone holds at most `LEAD_S`, so what has been heard can be counted here: a sample
    counts as played when its time has come, not when it was sent. Volume, pause and stop act
    on the phone, because it already holds the next words.
    """

    def __init__(self, sample_rate: int, phone: PhoneSource) -> None:
        self._phone = phone
        self._sent_samples = 0
        super().__init__(sample_rate, "none")

    def _tick(self) -> None:
        last = time.monotonic()
        while not self._closed:
            time.sleep(audio.FRAME_S)
            now = time.monotonic()
            self._advance(now - last)
            last = now

    def _advance(self, seconds: float) -> None:
        with self._lock:
            if self._paused:
                return
            self._played_samples = min(self._sent_samples, self._played_samples + round(seconds * self.sample_rate))
            room = self._played_samples + round(LEAD_S * self.sample_rate) - self._sent_samples
            chunk = bytes(self._buffer[:max(0, room) * 2])
            del self._buffer[:len(chunk)]
            self._sent_samples += len(chunk) // 2
            # Sent under the lock, so that a stop cannot be overtaken by the speech it cuts.
            if chunk:
                self._phone.send(b"A", chunk)

    def _control(self, do: str, **extra: float) -> None:
        self._phone.send(b"C", {"do": do, **extra})

    def begin(self) -> None:
        with self._lock:
            self._buffer.clear()
            self._played_samples, self._sent_samples, self._paused = 0, 0, False
            self._control("stop")

    def set_volume(self, volume: float) -> None:
        with self._lock:
            self._control("volume", volume=volume)

    def pause(self) -> None:
        with self._lock:
            self._paused = True
            self._control("pause")

    def resume(self) -> None:
        with self._lock:
            self._paused = False
            self._control("resume")

    def stop(self) -> None:
        with self._lock:
            self._buffer.clear()
            self._sent_samples, self._paused = self._played_samples, False
            self._control("stop")

    def pending_s(self) -> float:
        with self._lock:
            return (len(self._buffer) / 2 + self._sent_samples - self._played_samples) / self.sample_rate

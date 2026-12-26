"""Sound in and out for the desk bench: a microphone (or a scripted stand-in) that yields
20 ms frames of 16 kHz mono float32, and a speaker that can be ducked, paused and cut.
"""
from __future__ import annotations

from collections.abc import Iterator, Sequence
import math
from pathlib import Path
import queue
import threading
import time
import wave

import numpy as np

SAMPLE_RATE = 16_000
FRAME_SAMPLES = 320
FRAME_S = FRAME_SAMPLES / SAMPLE_RATE


def tones(frequencies: Sequence[float], sample_rate: int, *, note_s: float = 0.12, level: float = 0.3) -> bytes:
    """Short notes with faded edges, as 16-bit mono PCM."""
    count = int(note_s * sample_rate)
    fade = max(1, count // 6)
    samples: list[int] = []
    for frequency in frequencies:
        for index in range(count):
            envelope = min(1.0, min(index, count - 1 - index) / fade)
            samples.append(int(math.sin(2 * math.pi * frequency * index / sample_rate) * envelope * level * 32767))
    return np.asarray(samples, "<i2").tobytes()


def resample(audio: np.ndarray, source_rate: int, target_rate: int = SAMPLE_RATE) -> np.ndarray:
    """Linear interpolation. Good enough to replay synthetic test speech, not for measurements."""
    if source_rate == target_rate:
        return audio.astype(np.float32)
    positions = np.arange(int(len(audio) * target_rate / source_rate)) * (source_rate / target_rate)
    return np.interp(positions, np.arange(len(audio)), audio).astype(np.float32)


def trim(pcm: bytes, sample_rate: int, *, keep_s: float = 0.05) -> bytes:
    """Cut the silence around one spoken phrase (16-bit mono PCM)."""
    samples = np.frombuffer(pcm, "<i2")
    level = np.abs(samples.astype(np.float32))
    loud = np.flatnonzero(level > 0.03 * level.max(initial=0))
    if not len(loud):
        return b""
    keep = round(keep_s * sample_rate)
    return samples[max(0, loud[0] - keep):loud[-1] + keep].tobytes()


def read_wav(path: Path) -> np.ndarray:
    with wave.open(str(path)) as reader:
        if reader.getsampwidth() != 2:
            raise ValueError(f"{path}: expected 16-bit PCM")
        data = np.frombuffer(reader.readframes(reader.getnframes()), "<i2").astype(np.float32) / 32768
        if reader.getnchannels() > 1:
            data = data.reshape(-1, reader.getnchannels()).mean(axis=1)
        return resample(data, reader.getframerate())


def write_wav(path: Path, frames: Sequence[np.ndarray]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    audio = np.concatenate(frames) if len(frames) else np.zeros(0, np.float32)
    with wave.open(str(path), "wb") as writer:
        writer.setnchannels(1)
        writer.setsampwidth(2)
        writer.setframerate(SAMPLE_RATE)
        writer.writeframes((np.clip(audio, -1, 1) * 32767).astype("<i2").tobytes())
    path.chmod(0o600)


class MicSource:
    """The earphone's microphone through PortAudio. `dropped` counts input overflows."""

    def __init__(self, device: str | int | None = None) -> None:
        import sounddevice

        self.dropped = 0
        self._frames: queue.Queue[np.ndarray] = queue.Queue()
        self._stream = sounddevice.InputStream(
            samplerate=SAMPLE_RATE, channels=1, dtype="float32", blocksize=FRAME_SAMPLES,
            device=device, callback=self._on_audio,
        )
        info = sounddevice.query_devices(self._stream.device, "input")
        self.description = {"name": info["name"], "device_rate": info["default_samplerate"]}
        self._stream.start()

    def _on_audio(self, data, frame_count, when, status) -> None:
        if status and status.input_overflow:
            self.dropped += 1
        self._frames.put(data[:, 0].copy())

    def notify(self, event: str) -> None:
        """Scripted sources react to bench events; a real microphone does not."""

    def frames(self) -> Iterator[np.ndarray]:
        while True:
            yield self._frames.get()

    def close(self) -> None:
        self._stream.stop()
        self._stream.close()


class ScriptSource:
    """A stand-in microphone for tests without one: plays a list of steps in real time.

    Steps: `{"silence": seconds}`, `{"wav": path}`, `{"wait_for": event, "then_s": seconds}`
    (stay silent until the bench reports `event`, e.g. "reply_done" or "reply_audio"), and
    `{"command": {...}}`, handed to `on_command`. After the last step it stays silent.
    """

    def __init__(self, steps: Sequence[dict], *, realtime: bool = True, on_command=None) -> None:
        self.dropped = 0
        self.description = {"name": "script", "device_rate": SAMPLE_RATE}
        self._steps = list(steps)
        self._realtime = realtime
        self._on_command = on_command
        self._seen: dict[str, int] = {}
        self._lock = threading.Lock()
        self.finished = threading.Event()

    def notify(self, event: str) -> None:
        with self._lock:
            self._seen[event] = self._seen.get(event, 0) + 1

    def _count(self, event: str) -> int:
        with self._lock:
            return self._seen.get(event, 0)

    def frames(self) -> Iterator[np.ndarray]:
        silence = np.zeros(FRAME_SAMPLES, np.float32)
        started, sent = time.monotonic(), 0

        def pace() -> None:
            nonlocal sent
            sent += 1
            if self._realtime:
                delay = started + sent * FRAME_S - time.monotonic()
                if delay > 0:
                    time.sleep(delay)

        for step in self._steps:
            if "command" in step:
                if self._on_command is not None:
                    self._on_command(step["command"])
            elif "silence" in step:
                for _ in range(round(float(step["silence"]) / FRAME_S)):
                    pace()
                    yield silence
            elif "wav" in step:
                audio = read_wav(Path(step["wav"]))
                for start in range(0, len(audio) - FRAME_SAMPLES + 1, FRAME_SAMPLES):
                    pace()
                    yield audio[start:start + FRAME_SAMPLES]
            elif "wait_for" in step:
                seen = self._count(step["wait_for"])
                while self._count(step["wait_for"]) == seen:
                    pace()
                    yield silence
                for _ in range(round(float(step.get("then_s", 0)) / FRAME_S)):
                    pace()
                    yield silence
        self.finished.set()
        while True:
            pace()
            yield silence

    def close(self) -> None:
        pass


class Speaker:
    """Plays 16-bit mono PCM and reports how much of it has actually left the buffer.

    `device="none"` plays nothing but keeps real time, for runs without a sound device.
    """

    def __init__(self, sample_rate: int, device: str | int | None = None) -> None:
        self.sample_rate = sample_rate
        self._buffer = bytearray()
        self._lock = threading.Lock()
        self._volume = 1.0
        self._paused = False
        self._played_samples = 0
        self._stream = None
        self._ticker: threading.Thread | None = None
        self._closed = False
        if device == "none":
            self._ticker = threading.Thread(target=self._tick, name="voice-desk-null-speaker", daemon=True)
            self._ticker.start()
        else:
            import sounddevice

            self._stream = sounddevice.RawOutputStream(
                samplerate=sample_rate, channels=1, dtype="int16", device=device, callback=self._on_audio,
            )
            self._stream.start()

    def _pull(self, byte_count: int) -> bytes:
        with self._lock:
            if self._paused:
                return b""
            chunk = bytes(self._buffer[:byte_count])
            del self._buffer[:byte_count]
            self._played_samples += len(chunk) // 2
            volume = self._volume
        if volume != 1.0 and chunk:
            chunk = (np.frombuffer(chunk, "<i2") * volume).astype("<i2").tobytes()
        return chunk

    def _on_audio(self, out, frame_count, when, status) -> None:
        chunk = self._pull(frame_count * 2)
        out[:len(chunk)] = chunk
        out[len(chunk):] = b"\x00" * (frame_count * 2 - len(chunk))

    def _tick(self) -> None:
        step = int(self.sample_rate * FRAME_S) * 2
        while not self._closed:
            self._pull(step)
            time.sleep(FRAME_S)

    def begin(self) -> None:
        """Start counting a new reply."""
        with self._lock:
            self._buffer.clear()
            self._played_samples, self._paused, self._volume = 0, False, 1.0

    def write(self, pcm: bytes, gain: float = 1.0) -> None:
        if gain != 1.0:
            pcm = np.clip(np.frombuffer(pcm, "<i2") * gain, -32768, 32767).astype("<i2").tobytes()
        with self._lock:
            self._buffer.extend(pcm)

    def set_volume(self, volume: float) -> None:
        with self._lock:
            self._volume = volume

    def pause(self) -> None:
        with self._lock:
            self._paused = True

    def resume(self) -> None:
        with self._lock:
            self._paused, self._volume = False, 1.0

    def stop(self) -> None:
        """Cut the sound now and drop what was queued."""
        with self._lock:
            self._buffer.clear()
            self._paused, self._volume = False, 1.0

    def played_s(self) -> float:
        with self._lock:
            return self._played_samples / self.sample_rate

    def pending_s(self) -> float:
        with self._lock:
            return len(self._buffer) / 2 / self.sample_rate

    def close(self) -> None:
        self._closed = True
        if self._stream is not None:
            self._stream.stop()
            self._stream.close()

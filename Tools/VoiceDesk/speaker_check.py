"""How much a turn sounds like the user, asked of a program of your own.

The voiceprint and the model stay with that program, outside the repository. It runs beside
the bench, reads turns on its stdin and answers each with one score on its stdout. Messages
are framed as in `voice_tts.py`: a JSON header line, then `bytes` raw bytes.

    worker: {"type": "ready", "bytes": 0}                       once its model is loaded
    bench:  {"type": "score", "id": 7, "sample_rate": 16000, "speech_s": 2.1, "bytes": 96000}<PCM>
    worker: {"type": "score", "id": 7, "score": 0.53, "bytes": 0}
        or  {"type": "error", "id": 7, "message": "...", "bytes": 0}

The PCM is 16-bit signed little-endian mono: the whole turn, with the silence before and after
the words. `speech_s` is how much of it is speech. A higher score is more like the user. The
program ends when its stdin closes; what it writes to stderr goes to `speaker-check.log`.
"""
from __future__ import annotations

from collections.abc import Callable, Sequence
from concurrent.futures import Future, ThreadPoolExecutor
import logging
import math
from pathlib import Path
import subprocess
import threading
from typing import Any

import numpy as np

from audio import SAMPLE_RATE
from voice_tts import read_message, write_message

LOGGER = logging.getLogger("voice_desk")
READY_TIMEOUT_S = 60.0
SCORE_TIMEOUT_S = 10.0  # a program that takes this long is stuck; the turn went ahead long ago


class CheckUnavailable(RuntimeError):
    """The program did not start, stopped, or gave no usable score."""


class SpeakerCheck:
    """One program, one question at a time, on a thread of its own so that nobody waits for it."""

    def __init__(self, command: Sequence[str], *, log_path: Path | None = None,
                 ready_timeout_s: float = READY_TIMEOUT_S, score_timeout_s: float = SCORE_TIMEOUT_S) -> None:
        self._command = list(command)
        self._log_path = log_path
        self._ready_timeout_s, self._score_timeout_s = ready_timeout_s, score_timeout_s
        self._process: Any = None
        self._asked = 0
        self._work = ThreadPoolExecutor(max_workers=1, thread_name_prefix="voice-desk-speaker-check")

    def prepare(self) -> Future[None]:
        """Start the program unless it is running."""
        return self._work.submit(self._start)

    def score(self, frames: Sequence[np.ndarray], speech_s: float) -> Future[float]:
        return self._work.submit(self._score, list(frames), speech_s)

    def close(self) -> None:
        self._work.shutdown(wait=False, cancel_futures=True)
        self._stop()

    def _start(self) -> None:
        if self._process is not None and self._process.poll() is None:
            return
        self._stop()
        try:
            log = open(self._log_path, "ab") if self._log_path else subprocess.DEVNULL
            try:
                self._process = subprocess.Popen(
                    self._command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log)
            finally:
                if log is not subprocess.DEVNULL:
                    log.close()
            header = self._exchange(self._ready_timeout_s, lambda process: None)
            if header.get("type") != "ready":
                raise CheckUnavailable(f"unexpected first message {header.get('type')!r}")
        except (OSError, CheckUnavailable) as exc:
            LOGGER.warning("speaker check did not start, every turn passes: %s", exc)
            self._stop()

    def _score(self, frames: list[np.ndarray], speech_s: float) -> float:
        self._asked += 1
        pcm = np.clip(np.concatenate(frames) * 32768, -32768, 32767).astype("<i2").tobytes()
        question = {"type": "score", "id": self._asked, "sample_rate": SAMPLE_RATE, "speech_s": round(speech_s, 2)}
        answer = self._exchange(self._score_timeout_s, lambda process: write_message(process.stdin, question, pcm))
        if answer.get("type") != "score" or answer.get("id") != self._asked:
            raise CheckUnavailable(str(answer.get("message") or "the program did not answer the question"))
        try:
            score = float(answer["score"])
        except (KeyError, TypeError, ValueError) as exc:
            raise CheckUnavailable("the answer has no score") from exc
        if not math.isfinite(score):
            raise CheckUnavailable("the score is not a number")
        return score

    def _exchange(self, timeout_s: float, ask: Callable[[Any], None]) -> dict[str, Any]:
        """Ask and read one message. A program that is stuck is killed, so answers never get out of step."""
        process = self._process
        if process is None:
            raise CheckUnavailable("the program is not running")
        deadline = threading.Timer(timeout_s, process.kill)
        deadline.daemon = True
        deadline.start()
        try:
            ask(process)
            message = read_message(process.stdout)
        except (OSError, ValueError) as exc:
            self._stop()
            raise CheckUnavailable(f"the program stopped: {type(exc).__name__}") from exc
        finally:
            deadline.cancel()
        if message is None:
            self._stop()
            raise CheckUnavailable("the program stopped or took too long")
        return message[0]

    def _stop(self) -> None:
        process, self._process = self._process, None
        if process is None:
            return
        process.kill()
        process.wait()
        for stream in (process.stdin, process.stdout):
            try:
                stream.close()
            except OSError:
                pass

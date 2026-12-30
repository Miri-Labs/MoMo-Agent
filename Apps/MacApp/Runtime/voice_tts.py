"""Speech output for the earphone voice assistant: engine interface, worker client, spoken replies.

The dialogue layer (`voice_dialogue.py`) yields clauses of text. This module turns them
into audio, one clause after another, while the model is still writing the rest.

Parts:
- `SpeechEngine` is the interface every synthesis engine implements. Nothing above it
  knows which model produces the audio, so the engine can be swapped (Qwen3-TTS,
  GPT-SoVITS or another engine) without touching the dialogue layer or the phone.
- `WorkerSpeechEngine` runs an engine as a separate process with its own Python
  environment and talks to it over a small framed protocol. The synthesis libraries
  (MLX, PyTorch) never have to be installed into this runtime.
- `VoicePack` describes one voice: which engine, which built-in speaker or which
  reference clip, where it came from and under what terms.
- `SpokenReply` joins a `VoiceDialogueSession` to a `SpeechEngine` for one turn and
  supports barge-in: `interrupt()` stops both, `heard_text()` estimates what the user
  actually heard so the next turn can tell the model.

Audio everywhere in this module is 16-bit signed little-endian mono PCM.

Worker protocol. Commands to the worker are JSON lines on its stdin:
    {"type": "speak", "id": 3, "text": "..."}
    {"type": "cancel", "id": 3}          stops utterance 3 and anything queued before it
Messages from the worker are a JSON header line followed by `bytes` raw bytes:
    {"type": "ready", "sample_rate": 24000, "engine": "...", "voice": "...", "bytes": 0}
    {"type": "audio", "id": 3, "bytes": 24000}<24000 bytes of PCM>
    {"type": "done", "id": 3, "cancelled": false, "bytes": 0}
    {"type": "error", "id": 3, "message": "...", "bytes": 0}
"""
from __future__ import annotations

from collections.abc import Callable, Iterator, Mapping, Sequence
from dataclasses import dataclass, field
import argparse
import json
import logging
import os
from pathlib import Path
import queue
import shutil
import subprocess
import sys
import threading
import time
from typing import Any, BinaryIO, Protocol
import wave

from voice_dialogue import (
    DEFAULT_MODEL,
    Clause,
    DialogueConfig,
    ToolFinished,
    ToolStarted,
    TranscriptLog,
    TurnFinished,
    VoiceDialogueSession,
    build_system_prompt,
    default_data_dir,
)

LOGGER = logging.getLogger(__name__)

SAMPLE_WIDTH_BYTES = 2
DEFAULT_ENGINE = "qwen3-tts"
REPO_ROOT = Path(__file__).resolve().parents[3]
ENGINE_WORKER_SCRIPTS: Mapping[str, Path] = {
    "qwen3-tts": REPO_ROOT / "Tools/VoiceTTS/qwen3_tts_worker.py",
    "gpt-sovits": REPO_ROOT / "Tools/VoiceTTS/gpt_sovits_worker.py",
}
PLAYER_SCRIPT = REPO_ROOT / "Tools/VoiceTTS/play_pcm.py"


class SpeechUnavailable(RuntimeError):
    """The synthesis engine could not start or stopped answering."""


@dataclass(frozen=True)
class AudioChunk:
    """A piece of synthesised speech, ready to send to the earphone."""

    pcm: bytes
    sample_rate: int
    clause_index: int
    elapsed_s: float

    @property
    def duration_s(self) -> float:
        return len(self.pcm) / (SAMPLE_WIDTH_BYTES * self.sample_rate)


@dataclass(frozen=True)
class SpokenClause:
    text: str
    index: int
    audio_s: float


@dataclass(frozen=True)
class ReplyFinished:
    """Always the last event of `SpokenReply.run`."""

    turn: TurnFinished
    clauses: tuple[SpokenClause, ...]
    first_audio_s: float | None
    audio_s: float
    interrupted: bool
    speech_error: str | None


ReplyEvent = Clause | ToolStarted | ToolFinished | AudioChunk | ReplyFinished


class SpeechEngine(Protocol):
    """What the rest of the assistant needs from a synthesis engine."""

    sample_rate: int

    def start(self) -> None: ...

    def speak(self, text: str) -> Iterator[bytes]:
        """Yield PCM pieces for one clause as they are synthesised."""
        ...

    def cancel(self) -> None:
        """Stop the clause being synthesised. Safe to call from another thread."""
        ...

    def close(self) -> None: ...


def write_message(stream: BinaryIO, header: Mapping[str, Any], payload: bytes = b"") -> None:
    body = {**header, "bytes": len(payload)}
    stream.write(json.dumps(body, ensure_ascii=False).encode("utf-8") + b"\n" + payload)
    stream.flush()


def read_message(stream: BinaryIO) -> tuple[dict[str, Any], bytes] | None:
    """Read one framed message; None at end of stream. Raises ValueError on a malformed frame."""
    line = stream.readline()
    if not line:
        return None
    header = json.loads(line)
    if not isinstance(header, dict):
        raise ValueError("worker message header is not an object")
    size = int(header.get("bytes", 0))
    if size < 0:
        raise ValueError("worker message has a negative size")
    payload = b""
    while len(payload) < size:
        piece = stream.read(size - len(payload))
        if not piece:
            raise ValueError("worker stream ended inside a message")
        payload += piece
    return header, payload


@dataclass(frozen=True)
class VoicePack:
    """One voice. Packs live outside the repository when the voice is not ours to publish."""

    name: str
    engine: str = DEFAULT_ENGINE
    mode: str = "preset"
    speaker: str | None = None
    language: str | None = None
    reference_audio: Path | None = None
    reference_text: str | None = None
    engine_options: Mapping[str, str] = field(default_factory=dict)  # extra worker arguments, e.g. {"device": "cpu"}
    source: str = ""
    license: str = ""

    def __post_init__(self) -> None:
        if self.mode == "preset" and not self.speaker:
            raise ValueError(f"voice pack {self.name!r}: a preset voice needs 'speaker'")
        if self.mode == "clone" and not (self.reference_audio and self.reference_text):
            raise ValueError(f"voice pack {self.name!r}: a cloned voice needs 'reference_audio' and 'reference_text'")
        if self.mode == "trained" and not self.engine_options.get("model"):
            raise ValueError(f"voice pack {self.name!r}: a trained voice needs the engine option 'model'")
        if self.mode not in {"preset", "clone", "trained"}:
            raise ValueError(f"voice pack {self.name!r}: unknown mode {self.mode!r}")

    @classmethod
    def load(cls, path: Path) -> VoicePack:
        """Read `voice.json`. A relative `reference_audio` is resolved next to the file."""
        data = json.loads(path.read_text(encoding="utf-8"))
        reference = data.get("reference_audio")
        return cls(
            name=str(data.get("name") or path.parent.name),
            engine=str(data.get("engine") or DEFAULT_ENGINE),
            mode=str(data.get("mode") or "preset"),
            speaker=data.get("speaker"),
            language=data.get("language"),
            reference_audio=(path.parent / reference).resolve() if reference else None,
            reference_text=data.get("reference_text"),
            engine_options={str(key): str(value) for key, value in (data.get("engine_options") or {}).items()},
            source=str(data.get("source") or ""),
            license=str(data.get("license") or ""),
        )

    def worker_arguments(self) -> list[str]:
        arguments = ["--mode", self.mode]
        if self.speaker:
            arguments += ["--speaker", self.speaker]
        if self.language:
            arguments += ["--language", self.language]
        if self.reference_audio:
            arguments += ["--reference-audio", str(self.reference_audio)]
        if self.reference_text:
            arguments += ["--reference-text", self.reference_text]
        for key, value in self.engine_options.items():
            arguments += [f"--{key}", value]
        return arguments


DEFAULT_VOICE = VoicePack(name="vivian", speaker="Vivian", language="chinese", source="Qwen3-TTS built-in voice")


def build_worker_command(python: Path, pack: VoicePack, *, script: Path | None = None) -> list[str]:
    worker = script or ENGINE_WORKER_SCRIPTS.get(pack.engine)
    if worker is None:
        raise ValueError(f"no worker is registered for engine {pack.engine!r}")
    return [str(python), "-B", str(worker), *pack.worker_arguments()]


class WorkerSpeechEngine:
    """A synthesis engine running in its own process (see the worker protocol above)."""

    def __init__(
        self,
        command: Sequence[str],
        *,
        env: Mapping[str, str] | None = None,
        log_path: Path | None = None,
        ready_timeout_s: float = 180.0,
        chunk_timeout_s: float = 30.0,
        popen: Callable[..., Any] = subprocess.Popen,
    ) -> None:
        self.command = list(command)
        self._log_path = log_path
        self.sample_rate = 0
        self.description: dict[str, Any] = {}
        self._env = dict(env) if env is not None else None
        self._ready_timeout_s = ready_timeout_s
        self._chunk_timeout_s = chunk_timeout_s
        self._popen = popen
        self._process: Any = None
        self._messages: queue.Queue[tuple[dict[str, Any], bytes] | None] = queue.Queue()
        self._write_lock = threading.Lock()
        self._utterance = 0

    @property
    def alive(self) -> bool:
        return self._process is not None and self._process.poll() is None

    def start(self) -> None:
        if self._process is not None:
            raise RuntimeError("speech engine already started")
        log = subprocess.DEVNULL
        try:
            if self._log_path is not None:
                self._log_path.parent.mkdir(parents=True, exist_ok=True)
                log = open(self._log_path, "ab")
            self._process = self._popen(
                self.command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log, env=self._env
            )
        except OSError as exc:
            raise SpeechUnavailable(f"could not start the speech worker: {exc}") from exc
        finally:
            if log is not subprocess.DEVNULL:
                log.close()  # the worker keeps its own copy of the descriptor
        threading.Thread(target=self._read_stdout, name="voice-tts-reader", daemon=True).start()
        header, _ = self._next(self._ready_timeout_s)
        if header.get("type") != "ready" or not int(header.get("sample_rate", 0)) > 0:
            self.close()
            raise SpeechUnavailable(f"speech worker did not become ready: {header.get('message', header.get('type'))}")
        self.sample_rate = int(header["sample_rate"])
        self.description = {key: value for key, value in header.items() if key not in {"type", "bytes"}}

    def _read_stdout(self) -> None:
        stream = self._process.stdout
        try:
            while (message := read_message(stream)) is not None:
                self._messages.put(message)
        except (OSError, ValueError) as exc:
            LOGGER.warning("voice_tts_worker_stream_failed error=%s", exc)
        finally:
            self._messages.put(None)

    def _next(self, timeout_s: float) -> tuple[dict[str, Any], bytes]:
        try:
            message = self._messages.get(timeout=timeout_s)
        except queue.Empty as exc:
            raise SpeechUnavailable("speech worker stopped answering") from exc
        if message is None:
            self._messages.put(None)
            raise SpeechUnavailable("speech worker exited")
        return message

    def _send(self, payload: Mapping[str, Any]) -> None:
        if not self.alive:
            raise SpeechUnavailable("speech worker is not running")
        data = (json.dumps(payload, ensure_ascii=False) + "\n").encode("utf-8")
        try:
            with self._write_lock:
                self._process.stdin.write(data)
                self._process.stdin.flush()
        except OSError as exc:
            raise SpeechUnavailable(f"speech worker pipe closed: {exc}") from exc

    def speak(self, text: str) -> Iterator[bytes]:
        self._utterance += 1
        utterance = self._utterance
        self._send({"type": "speak", "id": utterance, "text": text})
        while True:
            header, payload = self._next(self._chunk_timeout_s)
            if header.get("id") != utterance:
                continue  # left over from a clause that was cancelled or abandoned
            kind = header.get("type")
            if kind == "audio":
                if payload:
                    yield payload
            elif kind == "done":
                return
            elif kind == "error":
                raise SpeechUnavailable(str(header.get("message") or "speech worker reported an error"))

    def cancel(self) -> None:
        try:
            self._send({"type": "cancel", "id": self._utterance})
        except SpeechUnavailable:
            pass

    def close(self) -> None:
        process, self._process = self._process, None
        if process is None:
            return
        try:
            process.stdin.close()
        except OSError:
            pass
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=3)
        try:
            process.stdout.close()
        except OSError:
            pass


def _drop_partial_word(text: str, cut: int) -> str:
    """Cut `text` at `cut`, moving back so a Latin-letter word is never split in the middle."""
    def latin(char: str) -> bool:
        return char.isascii() and char.isalnum()

    if 0 < cut < len(text) and latin(text[cut]):
        while cut > 0 and latin(text[cut - 1]):
            cut -= 1
    return text[:cut]


class SpokenReply:
    """One turn: recognised text in, clauses and audio out, with barge-in.

    `run` is consumed by the thread that plays or forwards the audio. `interrupt` may be
    called from any other thread (the one that hears the user start talking).
    """

    def __init__(
        self,
        session: Any,
        engine: SpeechEngine,
        *,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self._session = session
        self._engine = engine
        self._clock = clock
        self._interrupted = threading.Event()
        self._clauses: list[SpokenClause] = []

    def interrupt(self) -> None:
        self._interrupted.set()
        self._engine.cancel()
        self._session.interrupt()

    def heard_text(self, played_s: float) -> str:
        """Estimate the text the user heard, given how many seconds of audio were played."""
        heard: list[str] = []
        remaining = max(0.0, played_s)
        for clause in self._clauses:
            if clause.audio_s <= 0:
                continue
            if remaining >= clause.audio_s:
                heard.append(clause.text)
                remaining -= clause.audio_s
                continue
            heard.append(_drop_partial_word(clause.text, int(len(clause.text) * remaining / clause.audio_s)))
            break
        return "".join(heard)

    def run(self, text: str, *, heard_text: str | None = None) -> Iterator[ReplyEvent]:
        started = self._clock()
        events: queue.Queue[Any] = queue.Queue()

        def pump() -> None:
            try:
                for event in self._session.ask(text, heard_text=heard_text):
                    events.put(event)
            except Exception as exc:  # the consumer must always get a final event
                LOGGER.warning("voice_tts_dialogue_failed error=%s", exc)
                events.put(exc)

        threading.Thread(target=pump, name="voice-tts-dialogue", daemon=True).start()
        first_audio_s: float | None = None
        speech_error: str | None = None
        turn: TurnFinished | None = None
        while turn is None:
            event = events.get()
            if isinstance(event, Exception):
                turn = TurnFinished("".join(clause.text for clause in self._clauses), is_error=True)
            elif isinstance(event, TurnFinished):
                turn = event
            elif isinstance(event, Clause):
                yield event
                audio_s = 0.0
                if speech_error is None and not self._interrupted.is_set():
                    try:
                        for pcm in self._engine.speak(event.text):
                            if self._interrupted.is_set():
                                self._engine.cancel()  # interrupt() may have come before this clause had an id
                                break
                            chunk = AudioChunk(pcm, self._engine.sample_rate, event.index, self._clock() - started)
                            first_audio_s = first_audio_s if first_audio_s is not None else chunk.elapsed_s
                            audio_s += chunk.duration_s
                            yield chunk
                    except SpeechUnavailable as exc:
                        speech_error = str(exc)
                        LOGGER.warning("voice_tts_speak_failed error=%s", exc)
                self._clauses.append(SpokenClause(event.text, event.index, audio_s))
            else:
                yield event
        yield ReplyFinished(
            turn=turn,
            clauses=tuple(self._clauses),
            first_audio_s=first_audio_s,
            audio_s=sum(clause.audio_s for clause in self._clauses),
            interrupted=self._interrupted.is_set() or turn.interrupted,
            speech_error=speech_error,
        )


class WavSink:
    """Collects a reply's audio into one wav file."""

    def __init__(self, path: Path, sample_rate: int) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        self._file = wave.open(str(path), "wb")
        self._file.setnchannels(1)
        self._file.setsampwidth(SAMPLE_WIDTH_BYTES)
        self._file.setframerate(sample_rate)

    def write(self, pcm: bytes) -> None:
        self._file.writeframes(pcm)

    def close(self) -> None:
        self._file.close()


class PlayerSink:
    """Plays PCM on this Mac through a helper process, for listening tests.

    `played_s` is an estimate: playback is assumed to start at the first write and to run
    in real time. `stop` cuts the sound at once (barge-in); the next write starts again.
    """

    def __init__(
        self,
        command: Sequence[str],
        sample_rate: int,
        *,
        clock: Callable[[], float] = time.monotonic,
        popen: Callable[..., Any] = subprocess.Popen,
    ) -> None:
        self._command = [*command, "--rate", str(sample_rate)]
        self._sample_rate = sample_rate
        self._clock = clock
        self._popen = popen
        self._process: Any = None
        self._first_write: float | None = None
        self._written_s = 0.0

    def write(self, pcm: bytes) -> None:
        if self._process is None:
            self._process = self._popen(self._command, stdin=subprocess.PIPE, stderr=subprocess.DEVNULL)
            self._first_write, self._written_s = self._clock(), 0.0
        try:
            self._process.stdin.write(pcm)
            self._process.stdin.flush()
        except OSError as exc:
            raise SpeechUnavailable(f"audio player pipe closed: {exc}") from exc
        self._written_s += len(pcm) / (SAMPLE_WIDTH_BYTES * self._sample_rate)

    def played_s(self) -> float:
        if self._first_write is None:
            return 0.0
        return min(self._written_s, self._clock() - self._first_write)

    def stop(self) -> None:
        process, self._process = self._process, None
        if process is not None:
            process.kill()
            process.wait(timeout=3)

    def close(self) -> None:
        """Let the queued audio finish, then release the player."""
        process, self._process = self._process, None
        if process is None:
            return
        try:
            process.stdin.close()
        except OSError:
            pass
        process.wait(timeout=120)


def main(argv: Sequence[str] | None = None) -> int:
    """Type what the user would say; hear (or save) what the earphone would play, with timings."""
    parser = argparse.ArgumentParser(description=main.__doc__)
    parser.add_argument("--worker-python", type=Path, required=True, help="Python of the environment with the engine")
    parser.add_argument("--worker-script", type=Path, help="defaults to the worker registered for the voice's engine")
    parser.add_argument("--voice-pack", type=Path, help="voice.json; defaults to a built-in Qwen3-TTS voice")
    parser.add_argument("--play", action="store_true", help="play through this Mac's speakers")
    parser.add_argument("--out-dir", type=Path, help="write one wav per turn here")
    parser.add_argument("--interrupt-after", type=float, metavar="SECONDS", help="barge in this long after the first audio")
    parser.add_argument("--model", default=DEFAULT_MODEL)
    parser.add_argument("--web-search", action="store_true")
    parser.add_argument("--cheat-sheet", type=Path, help="local text file with facts about the user")
    parser.add_argument("--data-dir", type=Path, default=default_data_dir())
    args = parser.parse_args(argv)

    claude_bin = shutil.which("claude")
    if claude_bin is None:
        print("Claude Code is not installed or not on PATH.", file=sys.stderr)
        return 2
    pack = VoicePack.load(args.voice_pack.expanduser()) if args.voice_pack else DEFAULT_VOICE
    engine = WorkerSpeechEngine(
        build_worker_command(args.worker_python.expanduser(), pack, script=args.worker_script),
        env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"},
        log_path=args.data_dir / "tts-worker.log",
    )
    cheat_sheet = args.cheat_sheet.expanduser().read_text(encoding="utf-8") if args.cheat_sheet else ""
    config = DialogueConfig(
        workspace=args.data_dir / "workspace",
        claude_bin=claude_bin,
        model=args.model,
        system_prompt=build_system_prompt(cheat_sheet=cheat_sheet, web_search=args.web_search),
        tools=("WebSearch",) if args.web_search else (),
        pre_approved_tools=("WebSearch",) if args.web_search else (),
    )
    transcript = TranscriptLog(args.data_dir / "transcripts")
    session = VoiceDialogueSession(config)
    session.start()
    started = time.monotonic()
    try:
        engine.start()
        warm = session.warm_up()
        print(
            f"[ready in {time.monotonic() - started:.2f}s, dialogue {warm.total_s:.2f}s] "
            f"voice={pack.name} engine={pack.engine} rate={engine.sample_rate}",
            flush=True,
        )
        player = (
            PlayerSink([str(args.worker_python.expanduser()), "-B", str(PLAYER_SCRIPT)], engine.sample_rate)
            if args.play
            else None
        )
        heard: str | None = None
        for turn_index, line in enumerate(sys.stdin):
            said = line.strip()
            if not said:
                continue
            if said in {"/q", "/quit"}:
                break
            transcript.append("user", said, session_id=session.session_id)
            reply = SpokenReply(session, engine)
            wav = WavSink(args.out_dir / f"turn{turn_index:02d}.wav", engine.sample_rate) if args.out_dir else None
            finished: ReplyFinished | None = None
            barge_in: threading.Timer | None = None
            for event in reply.run(said, heard_text=heard):
                if isinstance(event, Clause):
                    print(f"[{event.elapsed_s:5.2f}s] {event.text}", flush=True)
                elif isinstance(event, ToolStarted):
                    print(f"[{event.elapsed_s:5.2f}s] (tool: {event.name})", flush=True)
                elif isinstance(event, ToolFinished):
                    print(f"[{event.elapsed_s:5.2f}s] (tool done in {event.seconds:.2f}s)", flush=True)
                elif isinstance(event, AudioChunk):
                    if barge_in is None and args.interrupt_after is not None:
                        barge_in = threading.Timer(args.interrupt_after, reply.interrupt)
                        barge_in.daemon = True
                        barge_in.start()
                    if wav is not None:
                        wav.write(event.pcm)
                    if player is not None:
                        player.write(event.pcm)
                else:
                    finished = event
            if barge_in is not None:
                barge_in.cancel()
            if wav is not None:
                wav.close()
            if finished is None or finished.turn.is_error:
                print("(turn failed)", file=sys.stderr, flush=True)
                break
            heard = None
            if finished.interrupted:
                played = player.played_s() if player is not None else (args.interrupt_after or 0.0)
                heard = reply.heard_text(played)
                if player is not None:
                    player.stop()
                print(f"(interrupted; heard about: {heard!r})", flush=True)
            elif player is not None:
                player.close()
            first = "-" if finished.first_audio_s is None else f"{finished.first_audio_s:.2f}s"
            print(f"(first audio {first}, speech {finished.audio_s:.1f}s)", flush=True)
            if finished.speech_error:
                print(f"(speech failed: {finished.speech_error})", file=sys.stderr, flush=True)
            spoken = heard if finished.interrupted else finished.turn.text
            if spoken:
                transcript.append("assistant", spoken, session_id=session.session_id)
            if finished.turn.end_conversation:
                print("(conversation ended)", flush=True)
                break
    except SpeechUnavailable as exc:
        print(f"Speech engine unavailable: {exc}", file=sys.stderr)
        return 3
    finally:
        engine.close()
        session.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

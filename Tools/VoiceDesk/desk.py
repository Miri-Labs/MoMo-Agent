"""Desk bench for the earphone voice assistant: one local web page that walks through the
wake word, the voices, a whole spoken conversation and barge-in, with the earphone
connected to this Mac instead of the phone.

  uv run --no-project --python 3.12 --with numpy --with sherpa-onnx --with onnxruntime \
      --with sounddevice python Tools/VoiceDesk/desk.py \
      --data-dir ~/somewhere-outside-the-repo --asr-model DIR --vad-model silero_vad.onnx \
      --wakeword-model DIR --worker-python PATH/TO/tts-env/bin/python

Then open http://127.0.0.1:8765. Everything recorded (audio, recognised text, results) is
written under `--data-dir` and nowhere else; the server listens on this machine only.

It stands in for the phone: microphone frames -> wake word -> voice activity + whole
utterance recognition -> `rules.TurnListener` -> `voice_dialogue` -> `voice_tts` -> speaker,
with `rules.BargeInMonitor` watching the microphone while the answer plays.
"""
from __future__ import annotations

import argparse
from collections import deque
from collections.abc import Callable
from concurrent.futures import Future
from dataclasses import asdict, replace
from datetime import datetime
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import logging
import math
import os
from pathlib import Path
import queue
import shlex
import shutil
import statistics
import sys
import threading
import time
from typing import Any

HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[1]
for extra in (str(REPO_ROOT / "Apps/MacApp/Runtime"), str(HERE)):
    if extra not in sys.path:
        sys.path.insert(0, extra)

import numpy as np

import audio
import models
import phone
import rules
import speaker_check
import voice_dialogue as vd
import voice_memory as vm
import voice_projects
import voice_tools
import voice_tts as vt

LOGGER = logging.getLogger("voice_desk")
FRAME_S = audio.FRAME_S
DUCKED_VOLUME = 0.3
MIN_TRIAL_SPEECH_S = 0.3
WAKE_GAP_FRAMES = 110        # a trial opens no sooner than 2.2 s after the last wake
SKIP_AFTER_WAKE_FRAMES = 8   # the tail of "MoMo" is not part of the request
WAIT_PHRASE_AFTER_S = 1.5    # no answer this long after the turn ended: say one short phrase
STILL_AFTER_S = 6.0          # a web search that stays silent this long: say that it is still going, every time
AFTER_PHRASE_S = 0.3         # an answer that comes right behind the phrase must not run into it
GREET_AFTER_S = 0.3          # quiet after the wake word: greet; someone who talks straight on is not greeted
GOODBYE_GRACE_S = 1.5        # after "那我先溜啦", time to say "等等" before it hangs up
LOOKUP_TOOLS = frozenset({"WebSearch", "search_memory", "read_memory", "today_todos"})  # "我查一下哦"
QUICK_TOOLS = frozenset({"remember", "tell_momo", "tell_project", "confirm_tell", "project_answers"})  # done before a phrase about waiting would be over
SPEAKER_WAIT_S = 0.3         # no score this long after the turn ended: it passes
YIELD_AFTER_S = 0.4          # "等一下" and then quiet: answer "你说" only if the user really stopped


def frames_of(seconds: float) -> int:
    return round(seconds / FRAME_S)


class Desk:
    """Owns the models and the state; `run` is the only thread that touches them."""

    def __init__(self, args: argparse.Namespace, source: Any) -> None:
        self.args = args
        self.source = source
        self.dir = args.data_dir.expanduser() / f"session-{datetime.now():%Y%m%d-%H%M%S}"
        (self.dir / "audio").mkdir(parents=True, mode=0o700)
        self.plan = json.loads((HERE / "plan.json").read_text(encoding="utf-8"))
        self.packs: dict[str, vt.VoicePack] = {}
        for path in sorted(args.voice_packs.expanduser().glob("*/voice.json")) if args.voice_packs else ():
            pack = vt.VoicePack.load(path)
            if pack.engine not in args.engine_pythons:
                LOGGER.warning("voice pack %s skipped: no --engine-python for %s", pack.name, pack.engine)
                continue
            listed = json.loads(path.read_text(encoding="utf-8"))
            self.packs[pack.name] = pack
            self.plan["voices"].append({"id": pack.name, "gain_db": listed.get("gain_db", 0), "note": listed.get("note", pack.engine)})
        self.trials = [
            {"group": group["id"], "phrase": phrase, "expect_wake": group["expect_wake"],
             "tail_s": group.get("tail_s", 0.6), "window_s": group.get("window_s", 7.0)}
            for group in self.plan["wake_groups"]
            for phrase in group["phrases"]
            for _ in range(group["repeat"])
        ]
        self.flag = models.SpeechFlag(args.vad_model.expanduser())
        self.asr = models.Recognizer(args.asr_model.expanduser())
        self.turn_model = models.TurnModel(args.turn_model.expanduser()) if args.turn_model else None
        self.wake = models.WakeDetector(args.wakeword_model.expanduser()) if args.wakeword_model else None
        self.endpoint = rules.EndpointConfig()
        self.barge = rules.BargeInConfig()
        self.barge_enabled = True
        self.engine: vt.WorkerSpeechEngine | None = None
        self.engine_voice: str | None = None
        self.engine_lock = threading.Lock()
        self.speaker: audio.Speaker | None = None
        self.voice = args.speaker             # picked for conversations; listening to a sample does not change it
        self.wanted_voice = args.speaker      # what the worker should be loading now
        self.phrases: dict[str, bytes] = {}   # the program's own short phrases, spoken by `phrases_voice`
        self.phrases_voice: str | None = None
        self.pickers = {"wait": rules.PhrasePicker(rules.WAIT_PHRASES), "lookup": rules.PhrasePicker(rules.LOOKUP_PHRASES),
                        "still": rules.PhrasePicker(rules.STILL_PHRASES),
                        "ask": rules.PhrasePicker(rules.ASK_PHRASES), "still_ask": rules.PhrasePicker(rules.ASK_STILL_PHRASES),
                        "yield": rules.PhrasePicker(rules.YIELD_PHRASES),
                        "goodbye": rules.PhrasePicker(rules.GOODBYE_PHRASES),
                        **{part: rules.PhrasePicker((*greetings, *rules.ANY_TIME_GREETINGS))
                           for part, greetings in rules.GREETINGS.items()}}
        self.inbox: queue.Queue[tuple] = queue.Queue()
        self.subscribers: list[queue.Queue] = []
        self.lock = threading.Lock()
        self.results: list[dict] = []
        self.mode = "idle"
        self.frame_index = 0
        self.last_wake_frame = -10**9
        self.ring: deque[np.ndarray] = deque(maxlen=frames_of(3.0))
        self.level_frames: list[np.ndarray] = []
        self.last_score: dict | None = None
        self.trial: dict | None = None
        self.unheard: dict | None = None  # the last trial in which no speech was detected
        self.free: dict | None = None
        self.conv: dict | None = None
        self.conv_state = "off"
        self.conv_count = 0
        self.listener: rules.TurnListener | None = None
        self.monitor: rules.BargeInMonitor | None = None
        self.session: vd.VoiceDialogueSession | None = None
        self.session_ready = threading.Event()
        self.reply: vt.SpokenReply | None = None
        self.reply_state: dict = {}
        self.reply_lock = threading.Lock()    # an answer that begins and a waiting phrase must not both win
        self.heard: str | None = None
        self.skip = 0
        self.may_yield = False                # the user has just interrupted and not finished a turn since
        self.yield_in: int | None = None      # frames of quiet left before "你说"
        self.greet_in: int | None = None      # frames of quiet left before the greeting
        self.saying: dict | None = None       # the greeting or goodbye being spoken, and what comes after it
        self.said: str | None = None          # the last of those, until the dialogue model has been told
        self.deaf_until = 0                   # frame until which sound is our own "你说"
        self.stopping = False
        self.speaker_check: speaker_check.SpeakerCheck | None = None
        if args.speaker_mode != "off":
            self.speaker_check = speaker_check.SpeakerCheck(shlex.split(args.speaker_check), log_path=self.dir / "speaker-check.log")
            self.speaker_check.prepare()
        self.enforcing = args.speaker_mode == "enforce"
        self.gate = rules.SpeakerGate(args.speaker_threshold or 0.0, args.speaker_min_seconds)
        self.scoring: tuple[Future[float], float] | None = None  # the turn being scored, and its seconds of speech
        self.held: dict | None = None         # what an interruption paused, until it is known whose voice it was
        self.reply_thread: threading.Thread | None = None
        self.calls: vm.CallLog | None = None
        self.hand_over: vm.HandOver | None = None
        if args.memory_dir or args.momo_cli:
            self.calls = vm.CallLog(args.data_dir.expanduser() / "calls")
        self.tool_servers: dict[str, dict[str, Any]] = {}
        if args.momo_cli:
            outbox = args.data_dir.expanduser().absolute() / "outbox"
            self.hand_over = vm.HandOver(vm.MomoCli(shlex.split(args.momo_cli)), self.calls, vm.Outbox(outbox))
            self.tool_servers = voice_tools.server_config(args.momo_cli, outbox)
            self.hand_over_calls()
        self.heard_turns: voice_projects.HeardTurns | None = None
        self.inbox_answers: voice_projects.Inbox | None = None
        if args.projects:
            folder = args.data_dir.expanduser().absolute()
            self.heard_turns = voice_projects.HeardTurns(folder / "heard.json")
            self.inbox_answers = voice_projects.Inbox(folder / "inbox")
            self.tool_servers |= voice_projects.server_config(
                args.projects.expanduser().absolute(), folder / "heard.json", folder / "inbox",
                args.project_cli or shlex.quote(args.claude_bin), args.project_wait)

    # ---- output to the page and to disk -------------------------------------------------

    def emit(self, kind: str, **data: Any) -> None:
        event = {"kind": kind, "t": round(time.time(), 3), **data}
        if kind != "level":
            self._append("events.jsonl", event)
        with self.lock:
            for subscriber in self.subscribers:
                subscriber.put(event)

    def record(self, result: dict) -> None:
        result = {"at": datetime.now().astimezone().isoformat(timespec="seconds"), **result}
        self.results.append(result)
        self._append("results.jsonl", result)

    def _append(self, name: str, item: dict) -> None:
        descriptor = os.open(self.dir / name, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        with os.fdopen(descriptor, "a", encoding="utf-8") as handle:
            handle.write(json.dumps(item, ensure_ascii=False) + "\n")

    def hello(self) -> dict:
        return {
            "kind": "hello", "mode": self.mode, "conv_state": self.conv_state, "dir": str(self.dir),
            "microphone": self.source.description, "wake_model": bool(self.wake),
            "wake_thresholds": [self.wake.stage1_threshold, self.wake.stage2_threshold] if self.wake else None,
            "voice": self.voice, "voice_ready": self.engine_voice,
            "dialogue_model": f"{self.args.model}（思考力度 {self.args.effort}）", "turn_model": bool(self.turn_model),
            "endpoint": asdict(self.endpoint), "barge": asdict(self.barge), "barge_enabled": self.barge_enabled,
            "done_trials": [r for r in self.results if r.get("type") == "trial"],
        }

    # ---- speech engine and speaker -------------------------------------------------------

    def start_engine(self, speaker_name: str) -> bool:
        """(Re)start the synthesis worker with one voice. Blocks while the model loads.
        False when another voice was asked for in the meantime."""
        with self.engine_lock:
            if speaker_name != self.wanted_voice:
                return False
            if self.engine is not None and self.engine_voice == speaker_name and self.engine.alive:
                return True
            started = time.monotonic()
            if self.engine is not None:
                self.engine.close()
                self.engine, self.engine_voice = None, None
            pack = self.packs.get(speaker_name) or vt.VoicePack(
                name=speaker_name.lower(), speaker=speaker_name, language="chinese")
            engine = vt.WorkerSpeechEngine(
                vt.build_worker_command(self.args.engine_pythons[pack.engine], pack),
                env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"},
                log_path=self.dir / "tts-worker.log",
            )
            engine.start()
            self.engine, self.engine_voice = engine, speaker_name
            if self.speaker is not None and self.speaker.sample_rate != engine.sample_rate:
                self.speaker.close()
                self.speaker = None
            if self.speaker is None:
                if isinstance(self.source, phone.PhoneSource):
                    self.source.rate = engine.sample_rate
                    self.speaker = phone.PhoneSpeaker(engine.sample_rate, self.source)
                else:
                    self.speaker = audio.Speaker(engine.sample_rate, self.args.output_device)
        self.emit("voice_ready", voice=speaker_name, seconds=round(time.monotonic() - started, 2))
        return True

    def prepare_phrases(self) -> None:
        """Speak the short phrases once per voice, so that they can later start without delay.

        A voice can slip on something this short, so each is recognised again; one that comes
        out wrong three times is left out.
        """
        def words(text: str) -> list[str]:
            # "跑啦" is often written down as "跑了"
            return [token for token in rules.tokens(text.replace("啦", "了")) if token not in rules.FILLERS]

        voice, engine = self.engine_voice, self.engine
        assert voice is not None and engine is not None
        folder = self.args.data_dir.expanduser() / "phrases"
        folder.mkdir(parents=True, exist_ok=True, mode=0o700)
        spoken: dict[str, bytes] = {}
        for phrase in (*rules.WAIT_PHRASES, *rules.LOOKUP_PHRASES, *rules.STILL_PHRASES, *rules.YIELD_PHRASES,
                       *rules.ASK_PHRASES, *rules.ASK_STILL_PHRASES,
                       *rules.ANY_TIME_GREETINGS, *(phrase for part in rules.GREETINGS.values() for phrase in part),
                       *rules.GOODBYE_PHRASES):
            key = hashlib.sha256(repr((voice, self.packs.get(voice), engine.sample_rate, phrase)).encode()).hexdigest()
            path = folder / f"{key[:24]}.pcm"
            if not path.exists():
                for _ in range(3):
                    pcm = audio.trim(b"".join(engine.speak(phrase)), engine.sample_rate)
                    samples = np.frombuffer(pcm, "<i2").astype(np.float32) / 32768
                    if words(self.asr.transcribe([audio.resample(samples, engine.sample_rate)])) == words(phrase):
                        break
                else:
                    LOGGER.warning("phrase left out voice=%s phrase=%s", voice, phrase)
                    continue
                partial = path.with_suffix(".partial")
                partial.write_bytes(pcm)
                partial.replace(path)
            spoken[phrase] = path.read_bytes()
        self.phrases, self.phrases_voice = spoken, voice

    def voice_gain(self) -> float:
        """Brings the voices to about the same loudness, so they can be compared fairly."""
        voice = next((v for v in self.plan["voices"] if v["id"] == self.engine_voice), {})
        return 10 ** (voice.get("gain_db", 0) / 20)

    def chime(self, kind: str) -> None:
        if self.speaker is None or isinstance(self.source, phone.PhoneSource):
            return  # the phone plays its own
        notes = {"wake": (660.0, 880.0), "end": (880.0, 660.0)}[kind]
        self.speaker.begin()
        self.speaker.write(audio.tones(notes, self.speaker.sample_rate))

    def load_voice_then_converse(self) -> None:
        voice = self.voice
        try:
            if self.start_engine(voice):
                self.prepare_phrases()
                self.inbox.put(("command", {"cmd": "conv_start"}))
        except Exception as exc:
            if voice != self.wanted_voice:
                return  # cut off by the next voice
            LOGGER.exception("voice failed to load")
            self.emit("error", where="voice", message=str(exc))

    def play_voice_sample(self, speaker_name: str) -> None:
        try:
            if not self.start_engine(speaker_name):
                return
            assert self.engine is not None and self.speaker is not None
            self.speaker.begin()
            self.emit("voice_playing", voice=speaker_name)
            for sentence in self.plan["voice_sentences"]:
                for pcm in self.engine.speak(sentence):
                    self.speaker.write(pcm, self.voice_gain())
            while self.speaker.pending_s() > 0.02:
                time.sleep(0.05)
            self.emit("voice_done", voice=speaker_name)
        except Exception as exc:
            if speaker_name != self.wanted_voice:
                return  # cut off by the next voice
            LOGGER.exception("voice sample failed")
            self.emit("error", where="voice", message=str(exc))

    # ---- the frame loop ------------------------------------------------------------------

    def run(self) -> None:
        for frame in self.source.frames():
            while True:
                try:
                    message = self.inbox.get_nowait()
                except queue.Empty:
                    break
                try:
                    self.handle(message)
                except Exception as exc:
                    LOGGER.exception("message failed")
                    self.emit("error", where=str(message[0]), message=str(exc))
            if self.stopping:
                break
            if frame is None:
                continue
            try:
                self.step(frame)
            except Exception as exc:
                LOGGER.exception("frame failed")
                self.emit("error", where=self.mode, message=str(exc))
                self.mode = "idle"

    def step(self, frame: np.ndarray) -> None:
        self.frame_index += 1
        self.ring.append(frame)
        speech = self.flag.feed(frame)
        score = self.wake.feed(frame) if self.wake else None
        if score:
            self.last_score = score
            if score["wake"]:
                self.last_wake_frame = self.frame_index
        self.level_frames.append(frame)
        if len(self.level_frames) >= 10:
            block = np.concatenate(self.level_frames)
            self.level_frames = []
            rms = float(np.sqrt(np.mean(block * block)))
            self.emit("level", db=round(20 * math.log10(max(rms, 1e-6)), 1), speech=speech,
                      zeros=bool(not block.any()), s1=round(self.last_score["s1"], 3) if self.last_score else None,
                      dropped=self.source.dropped)
        if self.mode == "trial":
            self.step_trial(frame, speech, score)
        elif self.mode == "free":
            self.step_free(frame, score)
        elif self.mode == "conv":
            self.step_conv(frame, speech, score)

    # ---- commands from the page ----------------------------------------------------------

    def handle(self, message: tuple) -> None:
        kind = message[0]
        if kind == "reply_done":
            self.on_reply_done(*message[1:])
        elif kind == "session_ready":
            if self.conv is not None and self.conv["id"] == message[1]:
                self.conv["warm_s"] = message[2]
                self.emit("session_ready", seconds=message[2])
        elif kind == "session_failed":
            if self.conv is not None and self.conv["id"] == message[1]:
                self.emit("error", where="dialogue", message=message[2])
                self.end_conversation("error")
        elif kind == "command":
            self.command(message[1])

    def command(self, body: dict) -> None:
        name = body.get("cmd")
        if name == "stop":
            self.leave_mode()
        elif name == "trial_start":
            self.leave_mode()
            index = int(body["index"])
            self.trial = {"index": index, **self.trials[index], "frames": list(self.ring)[-frames_of(0.5):],
                          "open": None, "woke": False, "wake_frame": None, "s1": 0.0, "s2": None,
                          "speech_frames": 0, "last_speech": None}
            self.mode = "trial"
        elif name == "trial_unheard" and self.unheard is not None and self.unheard["index"] == int(body["index"]):
            self.leave_mode()
            self.save_trial(self.unheard)
        elif name == "free_start":
            self.leave_mode()
            self.free = {"frames": [], "wakes": [], "seconds": float(body.get("seconds", 300))}
            self.mode = "free"
            self.emit("free_started", seconds=self.free["seconds"])
        elif name == "conv_start":
            self.leave_mode()
            if self.engine is None or self.engine_voice != self.voice or self.phrases_voice != self.voice:
                self.wanted_voice = self.voice
                self.emit("voice_loading", voice=self.voice)
                threading.Thread(target=self.load_voice_then_converse, daemon=True).start()
                return
            self.mode, self.conv_state = "conv", "waiting"
            self.emit("conv_state", state="waiting")
            self.await_phone()
        elif name == "hang_up" and self.conv is not None:
            self.end_conversation("phone_lost")
        elif name == "wake" and self.mode == "conv" and self.conv_state == "waiting":
            self.on_wake("button", None)
        elif name == "voice_sample" and self.mode != "conv":
            self.wanted_voice = str(body["voice"])
            threading.Thread(target=self.play_voice_sample, args=(str(body["voice"]),), daemon=True).start()
        elif name == "voice_pick" and self.mode != "conv":
            self.voice = self.wanted_voice = str(body["voice"])
            self.record({"type": "voice_pick", "voice": self.voice})
            threading.Thread(target=self.start_engine, args=(self.voice,), daemon=True).start()
        elif name == "set":
            if "endpoint" in body:
                self.endpoint = replace(self.endpoint, **{k: float(v) for k, v in body["endpoint"].items()})
            if "barge" in body:
                self.barge = replace(self.barge, **{k: float(v) for k, v in body["barge"].items()})
            if "barge_enabled" in body:
                self.barge_enabled = bool(body["barge_enabled"])
            self.record({"type": "settings", "endpoint": asdict(self.endpoint), "barge": asdict(self.barge),
                         "barge_enabled": self.barge_enabled})
            self.emit("settings", endpoint=asdict(self.endpoint), barge=asdict(self.barge),
                      barge_enabled=self.barge_enabled)
        elif name == "mark":
            self.record({"type": "mark", "ref": body.get("ref"), "tags": body.get("tags", []),
                         "note": body.get("note", "")})
        elif name == "quit":
            self.leave_mode()
            self.stopping = True

    def await_phone(self) -> None:
        if isinstance(self.source, phone.PhoneSource):
            self.source.ready.set()

    def leave_mode(self) -> None:
        if isinstance(self.source, phone.PhoneSource):
            self.source.ready.clear()
            self.source.end("stopped")
        if self.mode == "free" and self.free is not None:
            self.finish_free()
        if self.mode == "conv":
            if self.conv is not None:
                self.end_conversation("stopped")
            self.conv_state = "off"
            self.emit("conv_state", state="off")
        self.trial = None
        self.mode = "idle"

    # ---- section 1: wake word trials -----------------------------------------------------

    def step_trial(self, frame: np.ndarray, speech: bool, score: dict | None) -> None:
        trial = self.trial
        assert trial is not None
        if trial["open"] is None:
            if self.frame_index - self.last_wake_frame < WAKE_GAP_FRAMES:
                return
            trial["open"] = self.frame_index
            self.emit("trial_open", index=trial["index"])
        trial["frames"].append(frame)
        if speech:
            trial["speech_frames"] += 1
            trial["last_speech"] = self.frame_index
        if score:
            trial["s1"] = max(trial["s1"], score["s1"])
            if score["s2"] is not None:
                trial["s2"] = max(trial["s2"] or 0.0, score["s2"])
            if score["wake"] and not trial["woke"]:
                trial["woke"], trial["wake_frame"], trial["wake_at"] = True, self.frame_index, len(trial["frames"])
                self.chime("wake")
        # A cough or a click before the phrase must not end the trial.
        quiet = (trial["speech_frames"] >= frames_of(MIN_TRIAL_SPEECH_S) and not speech
                 and self.frame_index - trial["last_speech"] >= frames_of(1.2))
        if trial["woke"]:
            since = self.frame_index - trial["wake_frame"]
            finished = since >= frames_of(trial["tail_s"]) and (
                trial["tail_s"] <= 1.0 or quiet or since >= frames_of(8.0))
        else:
            finished = quiet or self.frame_index - trial["open"] >= frames_of(trial["window_s"])
        if finished:
            self.finish_trial()

    def finish_trial(self) -> None:
        trial, self.trial, self.mode = self.trial, None, "idle"
        assert trial is not None
        if not trial["speech_frames"] and not trial["woke"]:
            self.unheard = trial  # the user may still say this was a real attempt
            self.emit("trial_result", index=trial["index"], no_speech=True)
            return
        self.save_trial(trial)

    def save_trial(self, trial: dict) -> None:
        self.unheard = None
        name = f"audio/trial-{trial['index']:03d}-{trial['group']}.wav"
        audio.write_wav(self.dir / name, trial["frames"])
        delay = None
        if trial["woke"] and trial["tail_s"] <= 1.0:
            # The speech flag falls too late and too unevenly to time this; the level does not.
            levels = np.asarray([float(np.sqrt(np.mean(f * f))) for f in trial["frames"]])
            voice_end = int(np.flatnonzero(levels >= levels.max() * 0.1)[-1]) + 1
            delay = round((trial["wake_at"] - voice_end) * FRAME_S, 2)
        result = {"type": "trial", "index": trial["index"], "group": trial["group"], "phrase": trial["phrase"],
                  "expect_wake": trial["expect_wake"], "woke": trial["woke"], "s1": round(trial["s1"], 4),
                  "s2": None if trial["s2"] is None else round(trial["s2"], 4), "wake_after_voice_s": delay,
                  "file": name}
        self.results = [r for r in self.results if not (r.get("type") == "trial" and r["index"] == trial["index"])]
        self.record(result)
        self.emit("trial_result", **{k: v for k, v in result.items() if k != "type"})

    # ---- section 1, last part: free talk -------------------------------------------------

    def step_free(self, frame: np.ndarray, score: dict | None) -> None:
        free = self.free
        assert free is not None
        free["frames"].append(frame)
        if score and score["wake"]:
            wake = {"t": round(len(free["frames"]) * FRAME_S, 1), "s1": round(score["s1"], 4),
                    "s2": round(score["s2"], 4)}
            free["wakes"].append(wake)
            self.chime("wake")
            self.emit("free_wake", **wake)
        if len(free["frames"]) * FRAME_S >= free["seconds"]:
            self.finish_free()
            self.mode = "idle"

    def finish_free(self) -> None:
        free, self.free = self.free, None
        assert free is not None
        seconds = round(len(free["frames"]) * FRAME_S, 1)
        name = f"audio/free-talk-{datetime.now():%H%M%S}.wav"
        audio.write_wav(self.dir / name, free["frames"])
        result = {"type": "free_talk", "seconds": seconds, "wakes": free["wakes"], "file": name}
        self.record(result)
        self.emit("free_done", seconds=seconds, wakes=free["wakes"])

    # ---- sections 3 and 4: a spoken conversation -----------------------------------------

    def step_conv(self, frame: np.ndarray, speech: bool, score: dict | None) -> None:
        if self.conv_state == "waiting":
            if score and score["wake"]:
                self.on_wake("word", score)
        elif self.conv_state == "listening":
            if self.skip > 0:
                self.skip -= 1
                return
            assert self.listener is not None
            speech = speech and self.frame_index >= self.deaf_until
            self.step_yield(speech)
            if self.conv_state != "listening":
                return
            for event in self.listener.feed(frame, speech):
                self.on_turn_event(event)
            self.step_greeting(speech)
        elif self.conv_state == "saying":
            self.step_saying(frame, speech)
        elif self.conv_state == "replying" and self.barge_enabled and self.monitor is not None:
            for event in self.monitor.feed(frame, speech):
                self.on_barge_event(event)

    def on_wake(self, how: str, score: dict | None) -> None:
        self.conv_count += 1
        self.gate = replace(self.gate, rejected=0)
        self.reply_thread = None
        if self.speaker_check is not None:
            self.speaker_check.prepare()
        self.conv = {"id": self.conv_count, "turn": 0, "started": time.monotonic(), "warm_s": None,
                     "at": datetime.now().astimezone(), "lines": []}
        started = time.monotonic()
        cheat_sheet, sizes = vm.build_cheat_sheet(
            memory_dir=self.args.memory_dir, calls=self.calls, project_directory=self.args.project_directory,
            project_answers=self.inbox_answers.sheet() if self.inbox_answers is not None else "")
        if self.heard_turns is not None:
            self.heard_turns.clear()
        if sizes:
            self.emit("memory_loaded", characters=sizes, ms=round((time.monotonic() - started) * 1000))
        config = vd.DialogueConfig(
            workspace=self.dir / "workspace",
            claude_bin=self.args.claude_bin,
            model=self.args.model,
            effort=self.args.effort,
            system_prompt=vd.build_system_prompt(cheat_sheet=cheat_sheet, web_search=self.args.web_search,
                                                 memory_tools=voice_tools.SERVER_NAME in self.tool_servers,
                                                 project_tools=voice_projects.SERVER_NAME in self.tool_servers),
            tools=("WebSearch",) if self.args.web_search else (),
            pre_approved_tools=(*(("WebSearch",) if self.args.web_search else ()),
                                *(f"mcp__{server}" for server in self.tool_servers)),
            mcp_servers=self.tool_servers,
            # The few tools are known from the start, not looked up first.
            extra_env={"ENABLE_TOOL_SEARCH": "false"} if self.tool_servers else {},
        )
        session = self.session = vd.VoiceDialogueSession(config)
        ready = self.session_ready = threading.Event()
        conversation = self.conv["id"]

        def boot() -> None:
            try:
                session.start()
                warm = session.warm_up()
                if warm.is_error:
                    raise vd.DialogueUnavailable("the warm-up turn failed")
                self.inbox.put(("session_ready", conversation, round(warm.total_s, 2)))
            except Exception as exc:
                self.inbox.put(("session_failed", conversation, str(exc)))
            finally:
                ready.set()

        threading.Thread(target=boot, name="voice-desk-dialogue-boot", daemon=True).start()
        self.heard = self.said = None
        self.listen(skip=SKIP_AFTER_WAKE_FRAMES)
        self.greet_in = frames_of(GREET_AFTER_S)
        self.emit("wake", how=how, s1=score and round(score["s1"], 4), s2=score and round(score["s2"], 4),
                  conversation=conversation)
        self.source.notify("wake")

    def listen(self, *, skip: int = 0, seed: rules.BargeInEvent | None = None) -> None:
        self.listener = rules.TurnListener(
            self.asr.transcribe, self.endpoint, self.turn_model.sounds_finished if self.turn_model else None)
        self.may_yield, self.yield_in, self.greet_in = seed is not None, None, None
        if seed is not None:
            self.listener.seed(seed.frames, in_speech=seed.in_speech, voice_s=seed.voice_s)
        self.skip = skip
        self.monitor = None
        self.conv_state = "listening"
        self.emit("conv_state", state="listening")

    def step_greeting(self, speech: bool) -> None:
        """The wake word and then quiet: say hello. A request in the same breath gets its answer instead."""
        if self.greet_in is None:
            return
        self.greet_in = frames_of(GREET_AFTER_S) if speech else self.greet_in - 1
        if self.greet_in > 0:
            return
        self.greet_in = None
        assert self.listener is not None
        if rules.is_wake_tail(self.listener.text) and not self.say(
                rules.part_of_day(datetime.now().hour), self.listen_after_greeting):
            self.chime("wake")

    def listen_after_greeting(self) -> None:
        self.listen()
        assert self.listener is not None
        # An answer may begin on the greeting's last syllable.
        for frame in list(self.ring)[-frames_of(self.endpoint.pre_roll_s):]:
            self.listener.feed(frame, False)

    def say(self, kind: str, then: Callable[[], None], *, grace_s: float = 0.0) -> bool:
        """Speak a greeting or goodbye, wait `grace_s`, then do `then`. If the user cuts in, listen to them instead.
        False when this voice has no such phrase."""
        phrase = next((phrase for phrase in (self.pickers[kind].next() for _ in range(10)) if phrase in self.phrases), None)
        if phrase is None or self.speaker is None:
            return False
        self.speaker.begin()
        self.speaker.write(self.phrases[phrase], self.voice_gain())
        self.monitor = rules.BargeInMonitor(self.asr.transcribe, lambda: phrase, self.barge)
        self.saying, self.said = {"then": then, "grace": frames_of(grace_s)}, phrase
        self.listener = None
        self.conv_state = "saying"
        self.emit("conv_state", state="saying")
        self.emit("said", text=phrase)
        self.source.notify("said")
        return True

    def step_saying(self, frame: np.ndarray, speech: bool) -> None:
        assert self.saying is not None and self.monitor is not None and self.speaker is not None
        monitor, then = self.monitor, self.saying["then"]
        for event in monitor.feed(frame, speech) if self.barge_enabled else ():
            self.on_barge_event(event)
        # Someone who starts speaking on the last syllable is still heard out.
        if self.saying is None or self.speaker.pending_s() > 0.02 or monitor.judging:
            return
        self.saying["grace"] -= 1
        if self.saying["grace"] < 0:
            self.saying = None
            self.speaker.resume()
            then()

    def step_yield(self, speech: bool) -> None:
        """The user cut in with "等一下" and then went quiet: tell them to go ahead, once."""
        if self.yield_in is None:
            return
        self.yield_in = None if speech else self.yield_in - 1
        if self.yield_in != 0:
            return
        self.yield_in, self.may_yield = None, False
        if self.held is not None:  # "你说" must not be said over an answer that may go on
            if not self.is_the_user():
                self.drop_turn()
                return
            self.let_go()
        phrase = self.pickers["yield"].next()
        pcm = self.phrases.get(phrase)
        if pcm is None or self.speaker is None:
            return
        self.speaker.begin()
        self.speaker.write(pcm, self.voice_gain())
        self.deaf_until = self.frame_index + frames_of(len(pcm) / 2 / self.speaker.sample_rate + 0.2)
        self.emit("yielded", text=phrase)

    def on_turn_event(self, event: rules.TurnEvent) -> None:
        if event.kind == "no_speech":
            self.leave("silence")
            return
        if event.kind == "done" and event.reason.startswith("hold"):
            self.leave("hold_timeout")
            return
        assert self.conv is not None
        self.emit("turn", event=event.kind, conversation=self.conv["id"], index=self.turn_index(),
                  text=event.text, reason=event.reason,
                  required_s=event.required_s, silence_s=round(event.silence_s, 2), asr_ms=round(self.asr.last_ms),
                  sounds_finished=event.finished and round(event.finished, 3))
        if event.kind == "paused":
            self.score_turn(event)
            if event.reason.startswith("hold") and self.may_yield:
                self.yield_in = frames_of(YIELD_AFTER_S)
        elif event.kind == "discarded" and self.held is not None:
            self.take_back()
        elif event.kind == "done":
            if self.is_the_user():
                if self.held is not None:
                    self.let_go()
                self.start_reply(event)
            else:
                self.drop_turn()

    # ---- whose voice it is ---------------------------------------------------------------

    def turn_index(self) -> int:
        """The number of the turn being heard; an answer that is only held still has the one before."""
        assert self.conv is not None
        return self.conv["turn"] + (self.held is not None and self.held["state"] == "replying")

    def score_turn(self, event: rules.TurnEvent) -> None:
        """Ask at every pause, so that the score is there by the time the turn is over."""
        if self.speaker_check is None:
            return
        if self.scoring is not None:
            self.scoring[0].cancel()  # the turn went on
        self.scoring = self.speaker_check.score(event.frames, event.speech_s), event.speech_s

    def is_the_user(self) -> bool:
        """The verdict on the turn just heard. Only observed, it is written down and every turn passes."""
        if self.scoring is None:
            return True
        assert self.conv is not None
        (future, speech_s), self.scoring = self.scoring, None
        gate, ended = self.gate, time.monotonic()
        turn = {"conversation": self.conv["id"], "index": self.turn_index(), "speech_s": round(speech_s, 2)}

        def score_of(scored: Future[float]) -> float | None:
            if (error := scored.exception()) is not None:
                LOGGER.warning("no speaker score: %s", error)
                return None
            return scored.result()

        def judge(score: float | None) -> bool:
            result = gate.judge(speech_s, score)
            self.emit("speaker", **turn, result=result, passed=gate.rejected == 0, score=score and round(score, 4),
                      waited_ms=round((time.monotonic() - ended) * 1000))
            return gate.rejected == 0

        if not self.enforcing:
            future.add_done_callback(lambda scored: judge(score_of(scored)))
            return True
        try:
            future.exception(timeout=SPEAKER_WAIT_S)
        except TimeoutError:
            future.add_done_callback(lambda scored: self.emit("speaker_late", **turn, score=score_of(scored)))
            return judge(None)
        return judge(score_of(future))

    def drop_turn(self) -> None:
        """Somebody else spoke: no answer, no trace in the call, and after a few times no call."""
        self.source.notify("turn_dropped")
        if self.gate.rejected >= self.args.speaker_hang_up_after:
            self.end_conversation("not_the_user", chime=False)
        elif self.held is not None:
            self.take_back()
        else:
            self.listen()

    def hold(self, event: rules.BargeInEvent) -> None:
        """Someone cut in. Stay paused and listen; `let_go` or `take_back` follows once the turn is judged."""
        assert self.speaker is not None
        self.held = {"state": self.conv_state, "saying": self.saying, "monitor": self.monitor, "done": None}
        if self.conv_state == "replying":
            with self.reply_lock:
                self.reply_state["held"] = True
        self.speaker.pause()
        self.saying = None
        self.listen(seed=event)

    def let_go(self) -> None:
        """It was the user: what is left of the answer is dropped."""
        assert self.held is not None and self.speaker is not None
        held, self.held = self.held, None
        if held["state"] == "replying":
            self.cut_reply()
        else:
            self.speaker.stop()
            self.source.notify("interrupted")

    def take_back(self) -> None:
        """It was not the user: go on where it stopped."""
        assert self.held is not None and self.speaker is not None
        held, self.held = self.held, None
        self.listener = None
        self.conv_state, self.saying, self.monitor = held["state"], held["saying"], held["monitor"]
        self.emit("conv_state", state=self.conv_state)
        if held["state"] == "replying":
            self.reply_state["held"] = False
        self.speaker.resume()
        if held["done"] is not None:
            self.on_reply_done(*held["done"])

    def start_reply(self, event: rules.TurnEvent) -> None:
        assert self.conv is not None and self.session is not None and self.engine is not None
        assert self.speaker is not None
        conversation, index = self.conv["id"], self.conv["turn"]
        name = f"audio/conv-{conversation:02d}-turn-{index:02d}.wav"
        audio.write_wav(self.dir / name, event.frames)
        turn = {"type": "turn", "conversation": conversation, "index": index, "heard": event.text,
                "end_reason": event.reason, "waited_s": round(event.silence_s, 2),
                "speech_s": round(event.speech_s, 2), "asr_ms": round(self.asr.last_ms), "file": name,
                "sounds_finished": event.finished and round(event.finished, 3)}
        state = self.reply_state = {"text": "", "finished": False, "interrupted": False, "first_audio": None,
                                    "first_clause": None, "endpoint_at": time.monotonic(), "turn": turn,
                                    "phrase": None, "phrase_at": None, "phrase_s": 0.0,
                                    "phrase_ends": 0.0, "searching": False, "held": False}
        self.note_line("user", event.text)
        if self.heard_turns is not None:
            self.heard_turns.add(event.text)
        reply = self.reply = vt.SpokenReply(self.session, self.engine)
        self.monitor = rules.BargeInMonitor(self.asr.transcribe, lambda: (state["phrase"] or "") + state["text"], self.barge)
        self.speaker.begin()
        heard, self.heard = self.heard, None
        said, self.said = self.said, None
        session_ready, speaker, text, gain = self.session_ready, self.speaker, vd.with_said_note(event.text, said), self.voice_gain()

        previous = self.reply_thread

        def cover_wait(kind: str) -> None:
            """Say one short phrase if the answer has not begun; only a long search gets more than one."""
            with self.reply_lock:
                if state["finished"] or state["interrupted"] or state["held"] or state["first_clause"] is not None:
                    return
                if state["phrase"] and not kind.startswith("still"):
                    return
                phrase = self.pickers[kind].next()
                pcm = self.phrases.get(phrase)
                if pcm is None:
                    return
                pcm += bytes(2 * round(AFTER_PHRASE_S * speaker.sample_rate))
                seconds, at = len(pcm) / 2 / speaker.sample_rate, time.monotonic()
                state["phrase"] = (state["phrase"] or "") + phrase
                state["phrase_s"] += seconds
                state["phrase_ends"] = at + seconds
                at_s = round(at - state["endpoint_at"], 2)
                if state["phrase_at"] is None:
                    state["phrase_at"] = at_s
                speaker.write(pcm, gain)
            self.emit("wait_phrase", text=phrase, at_s=at_s)

        def cover_search(kind: str, still: str) -> None:
            cover_wait(kind)
            silent_since = max(time.monotonic(), state["phrase_ends"])
            while not state["finished"] and not state["interrupted"] and state["first_clause"] is None:
                if time.monotonic() - silent_since >= STILL_AFTER_S:
                    cover_wait(still)
                    silent_since = max(time.monotonic(), state["phrase_ends"])
                time.sleep(0.05)

        def speak() -> None:
            timer = threading.Timer(WAIT_PHRASE_AFTER_S, cover_wait, ("wait",))
            timer.daemon = True
            timer.start()
            if previous is not None:
                previous.join(timeout=10)  # an answer cut only now has to end before the next one begins
            session_ready.wait(timeout=90)
            finished = None
            running: list[tuple[str, float]] = []  # tools without an answer yet
            for item in reply.run(text, heard_text=heard):
                since = round(time.monotonic() - state["endpoint_at"], 2)
                if isinstance(item, vd.ToolFinished):
                    name = item.name.rpartition("__")[2]
                    running = [tool for tool in running if tool[0] != name]
                    self.emit("tool_done", name=name, ms=round(item.seconds * 1000), ok=not item.is_error)
                    continue
                if state["interrupted"] and not isinstance(item, vt.ReplyFinished):
                    continue  # nothing after a barge-in reaches the user
                if isinstance(item, vd.Clause):
                    with self.reply_lock:
                        state["text"] += item.text
                        state["first_clause"] = state["first_clause"] if state["first_clause"] is not None else since
                    self.emit("clause", text=item.text, at_s=since)
                elif isinstance(item, vd.ToolStarted):
                    name = item.name.rpartition("__")[2]
                    self.emit("tool", name=name, at_s=since)
                    running.append((name, since))
                    if name not in LOOKUP_TOOLS and name != "ask_project":
                        if name not in QUICK_TOOLS:
                            cover_wait("wait")
                    elif not state["searching"]:
                        state["searching"] = True
                        kinds = ("ask", "still_ask") if name == "ask_project" else ("lookup", "still")
                        threading.Thread(target=cover_search, args=kinds, name="voice-desk-search-wait", daemon=True).start()
                elif isinstance(item, vt.AudioChunk):
                    speaker.write(item.pcm, gain)
                    if state["first_audio"] is None:
                        state["first_audio"] = since
                        self.emit("first_audio", at_s=since)
                        self.source.notify("reply_audio")
                else:
                    finished = item
            for name, since in running:
                self.emit("tool_done", name=name, ms=round((time.monotonic() - state["endpoint_at"] - since) * 1000), ok=False, cut_off=True)
            timer.cancel()
            state["finished"] = True
            while (state["held"] or speaker.pending_s() > 0.02) and not state["interrupted"]:
                time.sleep(0.02)
            self.inbox.put(("reply_done", conversation, index, finished, state))

        self.reply_thread = threading.Thread(target=speak, name="voice-desk-reply", daemon=True)
        self.reply_thread.start()
        self.conv_state = "replying"
        self.emit("conv_state", state="replying")
        self.source.notify("turn_done")

    def note_line(self, role: str, text: str) -> None:
        """One line of the call's text, for the next call and for MoMo."""
        if self.conv is not None and text.strip():
            self.conv["lines"].append({"at": datetime.now().astimezone().isoformat(timespec="seconds"),
                                       "role": role, "text": text.strip()})

    def close_turn(self, state: dict, finished: vt.ReplyFinished | None, **extra: Any) -> dict:
        turn = {**state["turn"], "reply": state["text"], "first_clause_s": state["first_clause"],
                "first_audio_s": state["first_audio"], "wait_phrase": state["phrase"],
                "wait_phrase_s": state["phrase_at"], "warm_s": self.conv and self.conv["warm_s"], **extra}
        if state["first_audio"] is not None:
            turn["voice_end_to_audio_s"] = round(turn["waited_s"] + state["first_audio"], 2)
        if finished is not None:
            turn.update(audio_s=round(finished.audio_s, 2), speech_error=finished.speech_error,
                        dialogue_error=finished.turn.is_error)
        self.record(turn)
        self.note_line("assistant", extra.get("heard_by_user", state["text"]))
        state["noted"] = True
        return turn

    def on_reply_done(self, conversation: int, index: int, finished: vt.ReplyFinished | None, state: dict) -> None:
        if self.conv is None or self.conv["id"] != conversation or state["interrupted"] or state is not self.reply_state:
            return
        if self.held is not None:  # its last word was out just as someone cut in
            self.held["done"] = (conversation, index, finished, state)
            return
        assert self.speaker is not None
        self.speaker.resume()
        turn = self.close_turn(state, finished, interrupted=False)
        self.emit("reply_done", **{k: v for k, v in turn.items() if k not in {"type", "file"}})
        self.source.notify("reply_done")
        self.conv["turn"] += 1
        if finished is None or finished.turn.is_error:
            self.emit("error", where="dialogue", message="the turn failed")
            self.end_conversation("error")
        elif finished.turn.end_conversation:
            self.end_conversation("said_goodbye")
        else:
            self.listen()

    def on_barge_event(self, event: rules.BargeInEvent) -> None:
        assert self.speaker is not None and self.conv is not None
        self.emit("barge", event=event.kind, text=event.text, reason=event.reason, voice_s=round(event.voice_s, 2))
        if event.kind == "duck":
            self.speaker.set_volume(DUCKED_VOLUME)
        elif event.kind == "unduck":
            self.speaker.set_volume(1.0)
        elif event.kind == "pause":
            self.speaker.pause()
        elif event.kind == "resume":
            self.speaker.resume()
            self.record({"type": "barge_resume", "conversation": self.conv["id"], "index": self.conv["turn"],
                         "reason": event.reason, "heard": event.text, "voice_s": round(event.voice_s, 2)})
        elif self.enforcing:
            self.hold(event)
        elif self.saying is not None:
            self.saying = None
            self.speaker.stop()
            self.source.notify("interrupted")
            self.listen(seed=event)
        else:
            self.cut_reply()
            self.listen(seed=event)

    def cut_reply(self) -> None:
        assert self.speaker is not None and self.conv is not None and self.reply is not None
        state = self.reply_state
        with self.reply_lock:  # no waiting phrase may start after this
            state["interrupted"] = True
            played = self.speaker.played_s()
            self.speaker.stop()
        if not state["finished"]:
            self.reply.interrupt()
        self.heard = self.reply.heard_text(played - state["phrase_s"]) if state["first_audio"] is not None else ""
        turn = self.close_turn(state, None, interrupted=True, played_s=round(played, 2),
                               heard_by_user=self.heard, before_audio=state["first_audio"] is None)
        self.emit("interrupted", **{k: v for k, v in turn.items() if k not in {"type", "file"}})
        self.source.notify("interrupted")
        self.conv["turn"] += 1

    def leave(self, reason: str) -> None:
        """End a conversation the user has gone quiet in, with a goodbye they can still cut off."""
        if self.held is not None:
            self.let_go()
        if not self.say("goodbye", lambda: self.end_conversation(reason, chime=False), grace_s=GOODBYE_GRACE_S):
            self.end_conversation(reason)

    def hand_over_calls(self) -> None:
        """Give finished calls to MoMo in the background; what fails waits for the next time."""
        hand_over = self.hand_over
        assert hand_over is not None

        def work() -> None:
            started = time.monotonic()
            counts = hand_over.flush()
            if any(counts.values()):
                self.emit("handed_over", **counts, ms=round((time.monotonic() - started) * 1000))

        threading.Thread(target=work, name="voice-desk-hand-over", daemon=True).start()

    def keep_call(self, conversation: dict) -> None:
        if self.calls is None:
            return
        try:
            saved = self.calls.save(conversation["at"], conversation["lines"])
        except OSError as error:
            LOGGER.warning("call text not saved: %s", type(error).__name__)
            return
        if saved is not None and self.hand_over is not None:
            self.hand_over_calls()

    def end_conversation(self, reason: str, *, chime: bool = True) -> None:
        if self.held is not None:
            self.let_go()
        if self.conv_state == "replying" and not self.reply_state.get("noted"):
            self.note_line("assistant", self.reply_state["text"])  # hung up in the middle of an answer
        conversation, self.conv = self.conv, None
        session, self.session = self.session, None
        if self.speaker is not None and reason == "stopped":
            self.speaker.stop()
        elif chime:
            self.chime("end")
        if self.reply_state:
            self.reply_state["interrupted"] = True
        if session is not None:
            threading.Thread(target=session.close, daemon=True).start()
        self.listener = self.monitor = self.saying = None
        if self.heard_turns is not None:
            self.heard_turns.clear()
        if conversation is not None:
            self.record({"type": "conversation", "conversation": conversation["id"], "turns": conversation["turn"],
                         "end": reason, "seconds": round(time.monotonic() - conversation["started"], 1)})
            self.keep_call(conversation)
        self.conv_state = "waiting" if self.mode == "conv" else "off"
        self.emit("conversation_end", reason=reason)
        self.emit("conv_state", state=self.conv_state)
        self.source.notify("conversation_end")
        if isinstance(self.source, phone.PhoneSource):
            self.source.end(reason, chime=chime)
        if self.conv_state == "waiting":
            self.await_phone()

    # ---- summary -------------------------------------------------------------------------

    def summary(self) -> dict:
        trials = [r for r in self.results if r.get("type") == "trial"]
        groups: dict[str, dict] = {}
        for trial in trials:
            group = groups.setdefault(trial["group"], {"expect_wake": trial["expect_wake"], "said": 0, "woke": 0})
            group["said"] += 1
            group["woke"] += trial["woke"]
        turns = [r for r in self.results if r.get("type") == "turn"]
        marks: dict[str, int] = {}
        # Every change to a turn's tags or note is recorded; the last one counts.
        for mark in {r["ref"]: r for r in self.results if r.get("type") == "mark"}.values():
            for tag in mark["tags"]:
                marks[tag] = marks.get(tag, 0) + 1

        def median(key: str) -> float | None:
            values = [turn[key] for turn in turns if turn.get(key) is not None]
            return round(statistics.median(values), 2) if values else None

        return {
            "wake_groups": groups,
            "wake_delay_s": median_of([t["wake_after_voice_s"] for t in trials if t.get("wake_after_voice_s") is not None]),
            "free_talk": [{"seconds": r["seconds"], "wakes": len(r["wakes"])} for r in self.results if r.get("type") == "free_talk"],
            "voice": self.voice,
            "turns": len(turns),
            "interrupted_turns": sum(bool(turn.get("interrupted")) for turn in turns),
            "interrupted_before_audio": sum(bool(turn.get("before_audio")) for turn in turns),
            "barge_resumed": sum(r.get("type") == "barge_resume" for r in self.results),
            "median_waited_s": median("waited_s"),
            "median_asr_ms": median("asr_ms"),
            "median_first_clause_s": median("first_clause_s"),
            "median_first_audio_s": median("first_audio_s"),
            "median_voice_end_to_audio_s": median("voice_end_to_audio_s"),
            "marks": marks,
            "dropped_input_blocks": self.source.dropped,
            "dir": str(self.dir),
        }


def median_of(values: list[float]) -> float | None:
    return round(statistics.median(values), 2) if values else None


def make_handler(desk: Desk) -> type[BaseHTTPRequestHandler]:
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args: Any) -> None:
            pass

        def _send(self, body: bytes, content_type: str) -> None:
            self.send_response(200)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

        def _json(self, value: Any) -> None:
            self._send(json.dumps(value, ensure_ascii=False).encode(), "application/json; charset=utf-8")

        def do_GET(self) -> None:
            if self.path == "/":
                self._send((HERE / "page.html").read_bytes(), "text/html; charset=utf-8")
            elif self.path == "/plan":
                self._json({**desk.plan, "trials": [{k: t[k] for k in ("group", "phrase", "expect_wake")} for t in desk.trials]})
            elif self.path == "/summary":
                self._json(desk.summary())
            elif self.path == "/events":
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                mine: queue.Queue = queue.Queue()
                mine.put(desk.hello())
                with desk.lock:
                    desk.subscribers.append(mine)
                try:
                    while True:
                        try:
                            event = mine.get(timeout=10)
                            self.wfile.write(f"data: {json.dumps(event, ensure_ascii=False)}\n\n".encode())
                        except queue.Empty:
                            self.wfile.write(b": keep-alive\n\n")
                        self.wfile.flush()
                except OSError:
                    pass
                finally:
                    with desk.lock:
                        desk.subscribers.remove(mine)
            else:
                self.send_error(404)

        def do_POST(self) -> None:
            if self.path != "/command" or self.headers.get("Origin", f"http://{self.headers.get('Host')}") != f"http://{self.headers.get('Host')}":
                self.send_error(404)
                return
            body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))) or b"{}")
            desk.inbox.put(("command", body))
            self._json({"ok": True})

    return Handler


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Desk bench for the earphone voice assistant (local web page).")
    parser.add_argument("--data-dir", type=Path, required=True, help="recordings and results; keep it outside any repository")
    parser.add_argument("--asr-model", type=Path, required=True, help="folder of the offline X-ASR export")
    parser.add_argument("--vad-model", type=Path, required=True, help="silero_vad.onnx")
    parser.add_argument("--wakeword-model", type=Path, help="wake word package folder; without it use the page's button")
    parser.add_argument("--worker-python", type=Path, required=True, help="Python of the environment with the speech engine")
    parser.add_argument("--speaker", default="Vivian", help="voice to start with: a built-in one or a pack's name")
    parser.add_argument("--voice-packs", type=Path, help="folder of voice packs (*/voice.json) to offer beside the built-in voices")
    parser.add_argument("--engine-python", action="append", default=[], metavar="ENGINE=PATH",
                        help="Python for another engine the packs use, e.g. gpt-sovits=PATH")
    parser.add_argument("--model", default=vd.DEFAULT_MODEL)
    parser.add_argument("--effort", default=vd.DEFAULT_EFFORT, help="how hard the model thinks: low, medium, high")
    parser.add_argument("--turn-model", type=Path, help="TurnSense folder (am.mvn, model_int8.onnx); without it only the words decide when a turn is over")
    parser.add_argument("--no-web-search", dest="web_search", action="store_false")
    parser.add_argument("--memory-dir", type=Path, help="MoMo's memory folder (USER.md, MEMORY.md, MIND.md), read afresh for every conversation")
    parser.add_argument("--project-directory", type=Path, metavar="FILE", help="text about the user's projects, read afresh for every conversation")
    parser.add_argument("--projects", type=Path, metavar="FILE", help="JSON list of the project sessions the user may ask and write to; see voice_projects.py")
    parser.add_argument("--project-wait", type=float, default=voice_projects.WAIT_S, metavar="SECONDS", help="how long the user waits for a project's answer")
    parser.add_argument("--project-cli", metavar="COMMAND", help="command line that reaches a project session; default is claude")
    parser.add_argument("--momo-cli", metavar="COMMAND",
                        help="command line of MoMo's momo_cli.py without a subcommand; finished calls are handed to MoMo through it, and the dialogue model may use its memory")
    parser.add_argument("--speaker-mode", choices=("off", "observe", "enforce"), default="off",
                        help="compare every turn with the user's voice: write the scores down, or also ignore other people")
    parser.add_argument("--speaker-check", metavar="COMMAND", help="command line of the program that gives the scores; see speaker_check.py")
    parser.add_argument("--speaker-threshold", type=float, help="a turn with a lower score is someone else's")
    parser.add_argument("--speaker-min-seconds", type=float, default=1.6, help="a turn with less speech goes the way of the one before it")
    parser.add_argument("--speaker-hang-up-after", type=int, default=3, metavar="TURNS", help="turns in a row by someone else that end the call")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--input-device", help="name or index; default is the system input")
    parser.add_argument("--output-device", help="name or index; 'none' plays nothing")
    parser.add_argument("--phone", type=Path, metavar="CONFIG",
                        help="talk through the phone instead: JSON with host, port and token, the same file the phone has")
    parser.add_argument("--script", type=Path, help="JSON list of steps to use instead of a microphone (tests)")
    parser.add_argument("--exit-after-script", action="store_true")
    args = parser.parse_args(argv)
    if args.speaker_mode != "off" and (not args.speaker_check or args.speaker_threshold is None):
        parser.error("--speaker-mode needs --speaker-check and --speaker-threshold")
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(name)s %(message)s")

    args.claude_bin = shutil.which("claude")
    if args.claude_bin is None:
        print("Claude Code is not installed or not on PATH.", file=sys.stderr)
        return 2

    def as_device(value: str | None) -> str | int | None:
        return int(value) if value is not None and value.isdigit() else value

    args.memory_dir = args.memory_dir and args.memory_dir.expanduser()
    args.project_directory = args.project_directory and args.project_directory.expanduser()
    args.output_device = as_device(args.output_device)
    args.engine_pythons = {vt.DEFAULT_ENGINE: args.worker_python.expanduser()}
    for item in args.engine_python:
        engine_name, _, python = item.partition("=")
        args.engine_pythons[engine_name] = Path(python).expanduser()
    desk_box: list[Desk] = []
    if args.script:
        steps = json.loads(args.script.read_text(encoding="utf-8"))
        source: Any = audio.ScriptSource(steps, on_command=lambda body: desk_box[0].inbox.put(("command", body)))
    elif args.phone:
        source = phone.PhoneSource.from_config(args.phone, on_command=lambda body: desk_box[0].inbox.put(("command", body)))
    else:
        source = audio.MicSource(as_device(args.input_device))
    desk = Desk(args, source)
    desk_box.append(desk)
    print(f"results in {desk.dir}", flush=True)
    desk.start_engine(args.speaker)
    desk.prepare_phrases()
    server = ThreadingHTTPServer(("127.0.0.1", args.port), make_handler(desk))
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, name="voice-desk-http", daemon=True).start()
    print(f"open http://127.0.0.1:{args.port}", flush=True)
    if args.phone:
        print("waiting for the phone at %s:%d" % source.address, flush=True)
        desk.inbox.put(("command", {"cmd": "conv_start"}))
    if args.script and args.exit_after_script:
        def stop_when_done() -> None:
            source.finished.wait()
            time.sleep(1.0)
            desk.inbox.put(("command", {"cmd": "quit"}))
        threading.Thread(target=stop_when_done, daemon=True).start()
    try:
        desk.run()
    except KeyboardInterrupt:
        pass
    finally:
        desk.leave_mode()
        print(json.dumps(desk.summary(), ensure_ascii=False, indent=2), flush=True)
        if desk.engine is not None:
            desk.engine.close()
        if desk.speaker is not None:
            desk.speaker.close()
        if desk.speaker_check is not None:
            desk.speaker_check.close()
        source.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

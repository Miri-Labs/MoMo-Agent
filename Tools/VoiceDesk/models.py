"""The small models the desk bench runs on the microphone: wake word, voice activity, speech
recognition, and whether a sentence sounded finished. Each is loaded from files that stay outside the repository.
"""
from __future__ import annotations

from collections.abc import Sequence
import json
from pathlib import Path
import time

import numpy as np

SAMPLE_RATE = 16_000
FRAME_SAMPLES = 320
HOP_SAMPLES = 1_280       # the wake word is scored every 80 ms
MEL_INPUT_SAMPLES = 1_632  # 8 mel hops of 160 samples plus 352 of overlap


def join(frames: Sequence[np.ndarray]) -> np.ndarray:
    return np.concatenate(frames).astype(np.float32) if len(frames) else np.zeros(0, np.float32)


class WakeDetector:
    """Two-stage "Hey MoMo" detector, following the reference streaming detector step by step.

    `feed` takes one 20 ms frame and returns a score dict once every four frames (after
    about two seconds of history): `{"t", "s1", "s2", "wake"}`. Only the "and" rule is
    implemented; a package with another rule is refused, as on the phone.
    """

    FILES = {"mel": "melspectrogram.onnx", "emb": "embedding_model.onnx",
             "s1": "hey_momo_stage1.onnx", "s2": "hey_momo_verifier.onnx"}

    def __init__(self, model_dir: Path, *, threads: int = 1) -> None:
        import onnxruntime as ort

        self.spec = json.loads((model_dir / "spec.json").read_text(encoding="utf-8"))
        thresholds = self.spec["thresholds"]
        rule = thresholds.get("rule", "and")
        if rule != "and":
            raise ValueError(f"wake word package uses rule {rule!r}; only 'and' is supported")
        options = ort.SessionOptions()
        options.intra_op_num_threads = options.inter_op_num_threads = threads
        self._sessions = {
            key: ort.InferenceSession(str(model_dir / name), options, providers=["CPUExecutionProvider"])
            for key, name in self.FILES.items()
        }
        self.stage1_threshold = float(thresholds["stage1"])
        self.stage2_threshold = float(thresholds["stage2"])
        self._crops = [int(crop) for crop in self.spec["stage2"]["crop_samples"]]
        self._quiet_samples = int(float(thresholds["refractory_s"]) * SAMPLE_RATE)
        self.reset()

    def _run(self, key: str, value: np.ndarray) -> np.ndarray:
        session = self._sessions[key]
        return session.run(None, {session.get_inputs()[0].name: value})[0]

    def reset(self) -> None:
        self._audio = np.zeros(max(self._crops), np.float32)
        self._mel = np.zeros((0, 32), np.float32)
        self._embeddings = np.zeros((0, 96), np.float32)
        self._pending: list[np.ndarray] = []
        self._samples = 0
        self._last_wake = -10**9

    def feed(self, frame: np.ndarray) -> dict | None:
        self._pending.append(np.asarray(frame, np.float32))
        if len(self._pending) < HOP_SAMPLES // FRAME_SAMPLES:
            return None
        new = np.concatenate(self._pending)
        self._pending = []
        self._audio = np.concatenate([self._audio[len(new):], new])
        self._samples += len(new)
        if self._samples < MEL_INPUT_SAMPLES:
            return None
        mel = self._run("mel", self._audio[None, -MEL_INPUT_SAMPLES:] * 32767).reshape(-1, 32) / 10 + 2
        self._mel = np.concatenate([self._mel, mel])[-76:]
        if len(self._mel) < 76:
            return None
        embedding = self._run("emb", self._mel[None, :, :, None].astype(np.float32)).reshape(1, 96)
        self._embeddings = np.concatenate([self._embeddings, embedding])[-16:]
        if len(self._embeddings) < 16:
            return None
        score = {"t": self._samples / SAMPLE_RATE, "s2": None, "wake": False,
                 "s1": float(self._run("s1", self._embeddings[None])[0, 0])}
        if score["s1"] >= self.stage1_threshold:
            score["s2"] = max(float(self._run("s2", self._audio[None, -crop:])[0]) for crop in self._crops)
            if score["s2"] >= self.stage2_threshold and self._samples - self._last_wake >= self._quiet_samples:
                score["wake"], self._last_wake = True, self._samples
        return score


class SpeechFlag:
    """Silero voice activity detection: `feed` says whether the user is talking right now.

    The flag rises a few tens of milliseconds into speech and falls `min_silence_s` after
    it stops; `rules.EndpointConfig.vad_lag_s` accounts for the latter.
    """

    def __init__(self, model: Path, *, threshold: float = 0.5, min_silence_s: float = 0.1,
                 min_speech_s: float = 0.1) -> None:
        import sherpa_onnx

        config = sherpa_onnx.VadModelConfig()
        config.silero_vad.model = str(model)
        config.silero_vad.threshold = threshold
        config.silero_vad.min_silence_duration = min_silence_s
        config.silero_vad.min_speech_duration = min_speech_s
        config.silero_vad.max_speech_duration = 120.0
        config.sample_rate = SAMPLE_RATE
        config.num_threads = 1
        self._detector = sherpa_onnx.VoiceActivityDetector(config, buffer_size_in_seconds=30)

    def feed(self, frame: np.ndarray) -> bool:
        self._detector.accept_waveform(np.asarray(frame, np.float32))
        while not self._detector.empty():  # finished segments are not used; only the live flag is
            self._detector.pop()
        return bool(self._detector.is_speech_detected())

    def reset(self) -> None:
        self._detector.reset()


class TurnModel:
    """TurnSense: hears from the voice itself whether the speaker has finished.

    Features follow its reference front end: 80 mel bands, 7 frames stacked every 6, then the
    shift and scale of `am.mvn`. It judges the last eight seconds.
    """

    def __init__(self, model_dir: Path, *, threads: int = 2) -> None:
        import kaldi_native_fbank
        import onnxruntime as ort

        options = kaldi_native_fbank.FbankOptions()
        options.frame_opts.samp_freq = SAMPLE_RATE
        options.frame_opts.dither = 0.0
        options.frame_opts.window_type = "hamming"
        options.mel_opts.num_bins = 80
        options.energy_floor = 0
        self._new_fbank = lambda: kaldi_native_fbank.OnlineFbank(options)
        rows = [line.split() for line in (model_dir / "am.mvn").read_text(encoding="utf-8").splitlines()]
        shift, scale = (row[3:-1] for row in rows if row and row[0] == "<LearnRateCoef>")
        self._shift, self._scale = np.asarray(shift, np.float32), np.asarray(scale, np.float32)
        session_options = ort.SessionOptions()
        session_options.intra_op_num_threads, session_options.inter_op_num_threads = threads, 1
        self._session = ort.InferenceSession(
            str(model_dir / "model_int8.onnx"), session_options, providers=["CPUExecutionProvider"])
        self.last_ms = 0.0

    def sounds_finished(self, frames: Sequence[np.ndarray]) -> float:
        """Probability that the speech in `frames` is complete; the pause after it is included."""
        started = time.perf_counter()
        fbank = self._new_fbank()
        fbank.accept_waveform(SAMPLE_RATE, (join(frames)[-8 * SAMPLE_RATE:] * 32768).tolist())
        if not fbank.num_frames_ready:
            return 0.0
        mel = np.stack([fbank.get_frame(index) for index in range(fbank.num_frames_ready)])
        padded = np.concatenate([np.repeat(mel[:1], 3, axis=0), mel, np.repeat(mel[-1:], 7, axis=0)])
        stacked = np.stack([padded[start:start + 7].reshape(-1) for start in range(0, len(mel), 6)])
        features = ((stacked + self._shift) * self._scale).astype(np.float32)
        (scores,) = self._session.run(None, {
            "feats": features[None], "feat_lengths": np.asarray([len(features)], np.int64)})[0]
        if scores.min() < 0 or abs(float(scores.sum()) - 1) > 1e-3:  # logits
            scores = np.exp(scores - scores.max())
            scores = scores / scores.sum()
        self.last_ms = (time.perf_counter() - started) * 1000
        return float(scores[0])  # complete, incomplete, invalid


class Recognizer:
    """Whole-utterance X-ASR, the same export the phone app pins."""

    def __init__(self, model_dir: Path, *, threads: int = 2) -> None:
        import sherpa_onnx

        def one(pattern: str) -> str:
            (match,) = sorted(model_dir.glob(pattern))
            return str(match)

        self._recognizer = sherpa_onnx.OfflineRecognizer.from_transducer(
            encoder=one("encoder*.int8.onnx"), decoder=one("decoder*.onnx"), joiner=one("joiner*.int8.onnx"),
            tokens=one("tokens.txt"), num_threads=threads, provider="cpu", decoding_method="greedy_search",
        )
        self.last_ms = 0.0

    def transcribe(self, frames: Sequence[np.ndarray]) -> str:
        audio = join(frames)
        if len(audio) < SAMPLE_RATE // 10:
            return ""
        started = time.perf_counter()
        stream = self._recognizer.create_stream()
        stream.accept_waveform(SAMPLE_RATE, audio)
        self._recognizer.decode_stream(stream)
        self.last_ms = (time.perf_counter() - started) * 1000
        return stream.result.text.strip()

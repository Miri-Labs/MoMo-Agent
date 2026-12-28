"""Qwen3-TTS speech worker for the earphone voice assistant (Apple Silicon, MLX).

Speaks the worker protocol described in `Apps/MacApp/Runtime/voice_tts.py`: JSON commands
on stdin, framed 16-bit mono PCM on stdout. Run it with the Python of an environment that
has `requirements.txt` installed; the MoMo runtime itself never imports MLX.

  python qwen3_tts_worker.py --mode preset --speaker Vivian --language chinese
  python qwen3_tts_worker.py --mode clone --reference-audio ref.wav --reference-text "..."
  python qwen3_tts_worker.py --mode trained --model DIR

A trained voice is a fine-tuned Base model in MLX form. `DIR/voice.npy` holds the speaker
vector it was trained with, so it needs no reference clip.
"""
from __future__ import annotations

import argparse
import json
import os
import queue
import re
import sys
import threading
from pathlib import Path

PRESET_MODEL = "mlx-community/Qwen3-TTS-12Hz-0.6B-CustomVoice-4bit"
CLONE_MODEL = "mlx-community/Qwen3-TTS-12Hz-0.6B-Base-4bit"
# The first sentence after loading is slow, and so is the first one with English in it.
WARM_UP_TEXTS = ("嗯，我在。", "这个 bug 我看了一下，大概是 buffer 满了。")

# The model sometimes never ends a sentence and keeps babbling; very short ones are the worst.
CODEC_TOKENS_PER_S = 12.5
SHORT_WORDS = 6
SHORT_ATTEMPTS = 3
WORD_S = 0.55
TRAINED_WORD_S = 0.4  # a trained voice keeps a steady pace, so its cap can be tighter

# A trained voice now and then stops in the middle of a phrase, or far too long at a comma.
LONGEST_PAUSE_S = 0.25
PAUSE_FRAME_S = 0.01
QUIET_LEVEL = 0.04  # of the loudest frame so far, -28 dB

SLICE_S = 0.04
SEARCH_S = 0.006  # reaches the next vocal-cord period, down to about 85 Hz
VOICE_PERIOD_S = (0.0025, 0.0085)  # 400 to 118 Hz
STEADY_LIKENESS = 0.8  # between a slice and the same slice one period later
STEADY_CHANGE_DB = 3.0
CATCH_UP_S = 0.35  # a steady stretch makes up for a passage that kept its own speed within about this time


def longest_s(text: str, per_word_s: float = WORD_S) -> float:
    """Longest believable speech for `text`; normal readings stay below it."""
    return 1.5 + per_word_s * word_count(text)


def word_count(text: str) -> int:
    return len(re.findall(r"[A-Za-z']+|[0-9\u3400-\u9fff]", text))


class PauseLimiter:
    """Shortens the pauses inside one clause of streamed audio; the silence at its end stays."""

    def __init__(self, np, sample_rate: int) -> None:
        self.np = np
        self.frame = int(sample_rate * PAUSE_FRAME_S)
        self.keep_after = int(LONGEST_PAUSE_S / PAUSE_FRAME_S / 2)  # frames kept on each side of a cut
        self.loudest = 0.0
        self.rest = np.zeros(0, np.float32)  # less than one frame
        self.quiet = 0  # frames in the current pause
        self.held: list = []  # those that may still be cut

    def feed(self, samples):
        samples = self.np.concatenate([self.rest, samples])
        whole = len(samples) // self.frame * self.frame
        self.rest = samples[whole:]
        out = []
        for frame in samples[:whole].reshape(-1, self.frame):
            level = float(self.np.sqrt(self.np.mean(frame * frame)))
            self.loudest = max(self.loudest, level)
            if level < QUIET_LEVEL * self.loudest:
                self.quiet += 1
                # The start of a pause always stays, so it goes out at once: held back, it could let
                # the player run dry.
                (out if self.quiet <= self.keep_after else self.held).append(frame)
                continue
            out += [*self.held[-self.keep_after:], frame]
            self.quiet, self.held = 0, []
        return self.np.concatenate(out) if out else self.np.zeros(0, self.np.float32)

    def finish(self):
        return self.np.concatenate([*self.held, self.rest])


class SpeedChanger:
    """Makes streamed speech slower or faster and keeps its pitch (WSOLA).

    Overlapping slices are taken closer together than they are played. Each one is moved by a few
    milliseconds to where it best continues the slice before it, so the periods of the voice line up.
    Consonants and the edges of syllables keep their own speed, because changing it there makes the
    pitch jump. Steady vowels and pauses change more to make up for it.
    """

    def __init__(self, np, sample_rate: int, speed: float) -> None:
        self.np, self.speed = np, speed
        self.hop = int(sample_rate * SLICE_S / 2)  # half a slice is played before the next one starts
        self.search = int(sample_rate * SEARCH_S)
        self.periods = [int(sample_rate * seconds) for seconds in VOICE_PERIOD_S]
        self.catch_up = CATCH_UP_S * sample_rate
        self.fade = 0.5 - 0.5 * np.cos(np.pi * (np.arange(2 * self.hop) + 0.5) / self.hop)
        self.audio = np.zeros(self.search, np.float32)
        self.start = -self.search  # where `audio` begins in the clause
        self.slices = self.fed = 0
        self.planned = 0.0  # where the next slice would be taken without the search
        self.loudest = 1e-3
        self.previous = None  # where the last slice was taken
        self.tail = None

    def feed(self, samples):
        self.fed += len(samples)
        self.audio = self.np.concatenate([self.audio, samples])
        return self._play()

    def finish(self):
        silence = self.np.zeros(5 * self.hop + 2 * self.search, self.np.float32)
        self.audio = self.np.concatenate([self.audio, silence])
        return self._play(self.fed)

    def _play(self, end=float("inf")):
        np, hop, size, out = self.np, self.hop, 2 * self.hop, []
        while self.planned < end:
            planned = int(self.planned)
            follow_at = planned if self.previous is None else self.previous + hop
            if max(planned, follow_at) + size + hop > self.start + len(self.audio):
                break
            taken = planned
            if self.previous is not None:
                follow = self.audio[follow_at - self.start:][:size]
                area = self.audio[planned - self.search - self.start:][:size + 2 * self.search]
                taken += int(np.argmax(self._likeness(area, follow))) - self.search
            piece = self.audio[taken - self.start:][:size]
            faded = piece * self.fade
            out.append(piece[:hop] if self.tail is None else self.tail + faded[:hop])
            self.tail, self.previous = faded[hop:], taken
            self.slices += 1
            self.planned += hop * self._speed_at(self.audio[planned - self.start:][:size + hop])
            used = min(int(self.planned) - self.search, taken + hop) - self.start
            if used > 0:
                self.audio, self.start = self.audio[used:], self.start + used
        return np.concatenate(out).astype(np.float32) if out else np.zeros(0, np.float32)

    def _speed_at(self, samples):
        """Speed for the slice that opens `samples`, which run on for another half slice."""
        np, size = self.np, 2 * self.hop
        level, next_level = (float(np.sqrt(np.mean(part * part))) for part in (samples[:size], samples[self.hop:]))
        self.loudest = max(self.loudest * 0.9995, level)
        if level > QUIET_LEVEL * self.loudest:
            low, high = self.periods
            change_db = abs(20 * np.log10((next_level + 1e-4) / (level + 1e-4)))
            if change_db >= STEADY_CHANGE_DB or \
                    self._likeness(samples[low:high + size], samples[:size]).max() <= STEADY_LIKENESS:
                return 1.0
        behind = self.slices * self.hop * self.speed - self.planned
        limits = sorted((1.0, 2 * self.speed - 1))
        return min(max(self.speed + behind / self.catch_up, limits[0]), limits[1])

    def _likeness(self, area, piece):
        """How well `piece` matches each place in `area`, 1 being the same."""
        np, size = self.np, len(piece)
        energy = np.cumsum(np.concatenate([[0.0], area * area]))
        scale = np.sqrt((energy[size:] - energy[:-size]) * np.dot(piece, piece) + 1e-9)
        return np.correlate(area, piece, "valid") / scale


class GrowingCache:
    """Key/value cache that grows by concatenation, which `mx.compile` can trace."""

    def __init__(self, mx):
        self.mx, self.keys, self.values, self.offset = mx, None, None, 0

    def update_and_fetch(self, keys, values):
        if self.keys is not None:
            keys = self.mx.concatenate([self.keys, keys], axis=2)
            values = self.mx.concatenate([self.values, values], axis=2)
        self.keys, self.values, self.offset = keys, values, keys.shape[2]
        return keys, values


def trained_speech(model, mx, language: str, temperature: float, interval: float):
    """Speak with a trained voice.

    The same steps as the library's `generate`, but the 15 small-model runs that every 80 ms of
    audio needs are compiled into one.
    """
    talker, decoder = model.talker, model.speech_tokenizer.decoder
    config = model.config.talker_config
    end = config.codec_eos_token_id
    never = [token for token in range(config.vocab_size - 1024, config.vocab_size) if token != end]
    sampling = {"temperature": temperature, "top_k": 50, "top_p": 1.0}
    chunk = max(1, int(interval * CODEC_TOKENS_PER_S))

    def fine_codes(first, hidden):
        cache = [GrowingCache(mx) for _ in talker.code_predictor.model.layers]
        tokens, codes = model._predict_code_tokens(first, hidden, code_cache=cache, **sampling)
        return codes, model._codec_embeds_for_tokens(tokens)

    fine_codes = mx.compile(fine_codes, inputs=[mx.random.state], outputs=[mx.random.state])

    def audio(codes):
        return model.sample_rate, decoder.streaming_step(mx.stack(codes, axis=2)).squeeze(1)[0]

    def generate(text: str, max_tokens: int):
        inputs, trailing, padding = model._prepare_generation_inputs(
            text, language=language, speaker=None, ref_audio=mx.zeros(24000), ref_text=None)
        cache = talker.make_cache()
        spoken, waiting = [], []
        decoder.reset_streaming_state()
        for step in range(max_tokens):
            logits, hidden = talker(inputs, cache=cache)
            first = model._sample_token(logits, repetition_penalty=1.05, generated_tokens=spoken or None,
                                        suppress_tokens=never, **sampling)
            codes, embedding = fine_codes(first, hidden[:, -1:, :])
            inputs = embedding + (trailing[:, step:step + 1, :] if step < trailing.shape[1] else padding)
            mx.eval(inputs, codes, first)
            if first.item() == end:
                break
            spoken.append(first.item())
            waiting.append(codes)
            if len(waiting) == chunk:
                yield audio(waiting)
                waiting = []
        if waiting:
            yield audio(waiting)
        decoder.reset_streaming_state()

    return generate


def write_message(stream, header: dict, payload: bytes = b"") -> None:
    stream.write(json.dumps({**header, "bytes": len(payload)}, ensure_ascii=False).encode("utf-8") + b"\n" + payload)
    stream.flush()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--mode", choices=("preset", "clone", "trained"), default="preset")
    parser.add_argument("--speaker", default="Vivian")
    parser.add_argument("--language", default="chinese")
    parser.add_argument("--reference-audio")
    parser.add_argument("--reference-text")
    parser.add_argument("--model", help="override the model id for the chosen mode")
    parser.add_argument("--temperature", type=float, default=0.9, help="lower is steadier, higher is livelier")
    parser.add_argument("--speed", type=float, default=1.0, help="below 1 speaks slower, at the same pitch")
    parser.add_argument("--interval", type=float, default=0.5, help="seconds of audio per chunk")
    args = parser.parse_args()
    if args.mode == "clone" and not (args.reference_audio and args.reference_text):
        parser.error("--mode clone needs --reference-audio and --reference-text")
    if args.mode == "trained" and not args.model:
        parser.error("--mode trained needs --model")

    # Libraries print to stdout; keep the protocol on a private copy and send their output to stderr.
    protocol = os.fdopen(os.dup(1), "wb")
    os.dup2(2, 1)

    try:
        import mlx.core as mx
        import numpy as np
        from mlx_audio.tts.utils import load_model

        model_id = args.model or (CLONE_MODEL if args.mode == "clone" else PRESET_MODEL)
        model = load_model(Path(model_id) if args.mode == "trained" else model_id)
        if args.mode == "trained":
            trained_voice = mx.array(np.load(Path(model_id) / "voice.npy"))[None]
            model.extract_speaker_embedding = lambda *_, **__: trained_voice
    except Exception as exc:  # report through the protocol so the runtime can show a reason
        write_message(protocol, {"type": "error", "message": f"could not load the model: {exc}"})
        return 1

    voice: dict = {"lang_code": args.language, "temperature": args.temperature}
    if args.mode == "clone":
        voice.update(ref_audio=args.reference_audio, ref_text=args.reference_text)
    elif args.mode == "preset":
        voice["voice"] = args.speaker

    cancelled_up_to = 0
    commands: queue.Queue = queue.Queue()

    def read_commands() -> None:
        nonlocal cancelled_up_to
        for line in sys.stdin:
            try:
                command = json.loads(line)
            except ValueError:
                continue
            if command.get("type") == "cancel":
                cancelled_up_to = max(cancelled_up_to, int(command.get("id", 0)))
            elif command.get("type") == "speak":
                commands.put(command)
        commands.put(None)

    trained = args.mode == "trained"
    if trained:
        generate_trained = trained_speech(model, mx, args.language, args.temperature, args.interval)
    word_s = TRAINED_WORD_S if trained else WORD_S

    def to_pcm(samples) -> bytes:
        return (np.clip(samples, -1.0, 1.0) * 32767.0).astype("<i2").tobytes()

    def synthesise(text: str):
        limit = int(longest_s(text, word_s) * CODEC_TOKENS_PER_S)
        if trained:
            chunks = generate_trained(" ".join(text.split()), limit) if text.strip() else ()
        else:
            chunks = ((result.sample_rate, result.audio) for result in model.generate(
                text=text, stream=True, streaming_interval=args.interval, max_tokens=limit, **voice))
        limiter = changer = None
        for rate, audio in chunks:
            samples = np.clip(np.array(audio).reshape(-1), -1.0, 1.0)
            if trained:
                limiter = limiter or PauseLimiter(np, rate)
                samples = limiter.feed(samples)
            if args.speed != 1:
                changer = changer or SpeedChanger(np, rate, args.speed)
                samples = changer.feed(samples)
            if len(samples):
                yield rate, to_pcm(samples)
        rest = limiter.finish() if limiter else np.zeros(0, np.float32)
        if changer:
            rest = np.concatenate([changer.feed(rest), changer.finish()])
        if len(rest):
            yield rate, to_pcm(rest)

    def speak(text: str, is_cancelled):
        """Long clauses stream; a short one is finished first, and read again when it ran on.

        A trained voice ends its short sentences (240 of 240 tested), so it always streams: waiting
        for a short clause in the middle of a reply is what makes the reply pause.
        """
        if trained or word_count(text) > SHORT_WORDS:
            yield from (pcm for _, pcm in synthesise(text))
            return
        best = None
        for _ in range(SHORT_ATTEMPTS):
            pcm, rate = b"", 1
            for rate, chunk in synthesise(text):
                if is_cancelled():
                    return
                pcm += chunk
            if best is None or len(pcm) < len(best):
                best = pcm
            if len(pcm) / 2 / rate * args.speed < longest_s(text, word_s) - 0.2:
                break
        yield best

    sample_rate = 0
    try:
        for text in WARM_UP_TEXTS:
            for chunk_rate, _ in synthesise(text):
                sample_rate = chunk_rate
    except Exception as exc:  # a bad reference clip shows up here
        write_message(protocol, {"type": "error", "message": f"warm-up failed: {exc}"})
        return 1
    write_message(protocol, {"type": "ready", "sample_rate": sample_rate, "engine": "qwen3-tts", "model": model_id,
                             "voice": args.speaker if args.mode == "preset" else args.mode})
    threading.Thread(target=read_commands, daemon=True).start()

    while (command := commands.get()) is not None:
        utterance = int(command.get("id", 0))
        cancelled = utterance <= cancelled_up_to
        try:
            if not cancelled:
                for pcm in speak(str(command.get("text", "")), lambda: utterance <= cancelled_up_to):
                    if utterance <= cancelled_up_to:
                        break
                    write_message(protocol, {"type": "audio", "id": utterance}, pcm)
                cancelled = utterance <= cancelled_up_to
            write_message(protocol, {"type": "done", "id": utterance, "cancelled": cancelled})
        except BrokenPipeError:
            return 0
        except Exception as exc:
            write_message(protocol, {"type": "error", "id": utterance, "message": str(exc)})
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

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


def longest_s(text: str, per_word_s: float = WORD_S) -> float:
    """Longest believable speech for `text`; normal readings stay below it."""
    return 1.5 + per_word_s * word_count(text)


def word_count(text: str) -> int:
    return len(re.findall(r"[A-Za-z']+|[0-9\u3400-\u9fff]", text))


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
    elif args.mode == "trained":
        voice["ref_audio"] = mx.zeros(24000)  # only asks for a speaker vector, which is the trained one
    else:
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

    word_s = TRAINED_WORD_S if args.mode == "trained" else WORD_S

    def synthesise(text: str):
        limit = int(longest_s(text, word_s) * CODEC_TOKENS_PER_S)
        for result in model.generate(text=text, stream=True, streaming_interval=args.interval, max_tokens=limit, **voice):
            mx.eval(result.audio)
            samples = np.clip(np.array(result.audio).reshape(-1), -1.0, 1.0)
            yield result.sample_rate, (samples * 32767.0).astype("<i2").tobytes()

    def speak(text: str, is_cancelled):
        """Long clauses stream; a short one is finished first, and read again when it ran on."""
        if word_count(text) > SHORT_WORDS:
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
            if len(pcm) / 2 / rate < longest_s(text, word_s) - 0.2:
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

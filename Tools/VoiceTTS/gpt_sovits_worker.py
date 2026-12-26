"""GPT-SoVITS speech worker for the earphone voice assistant.

Speaks the worker protocol described in `Apps/MacApp/Runtime/voice_tts.py`: JSON commands
on stdin, framed 16-bit mono PCM on stdout. Run it with the Python of a GPT-SoVITS
installation; `--install` is the folder of its checkout, with the pretrained models in place.

  python gpt_sovits_worker.py --install ~/GPT-SoVITS --version v2ProPlus --device mps \
    --reference-audio ref.wav --reference-text "..."

The reference clip must be 3 to 10 seconds long.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import queue
import re
import sys
import threading

PRETRAINED = "GPT_SoVITS/pretrained_models/"
WEIGHTS = {  # versions that can stream on a Mac
    "v2": (
        PRETRAINED + "gsv-v2final-pretrained/s1bert25hz-5kh-longer-epoch=12-step=369668.ckpt",
        PRETRAINED + "gsv-v2final-pretrained/s2G2333k.pth",
    ),
    "v2ProPlus": (PRETRAINED + "s1v3.ckpt", PRETRAINED + "v2Pro/s2Gv2ProPlus.pth"),
}
# Semantic tokens (25 a second) per streamed chunk, and how many two chunks share. Upstream's 16 and 2
# start 0.2 s sooner, but slur more words.
CHUNK_TOKENS, OVERLAP_TOKENS = 32, 4
LANGUAGES = {"chinese": "zh", "english": "en"}  # "zh" also reads English words inside Chinese
# The first sentence after loading is slow, and so is the first one with English in it.
WARM_UP_TEXTS = ("嗯，我在。", "这个 bug 我看了一下，大概是 buffer 满了。")


def longest_s(text: str) -> float:
    """No normal reading of `text` takes this long; past it the model is babbling."""
    return 1.5 + 0.55 * len(re.findall(r"[A-Za-z']+|[0-9㐀-鿿]", text))


def write_message(stream, header: dict, payload: bytes = b"") -> None:
    line = json.dumps({**header, "bytes": len(payload)}, ensure_ascii=False).encode("utf-8")
    stream.write(line + b"\n" + payload)
    stream.flush()


def main() -> int:
    parser = argparse.ArgumentParser(description="GPT-SoVITS speech worker")
    parser.add_argument("--install", type=Path, required=True, help="folder of the GPT-SoVITS checkout")
    parser.add_argument("--mode", choices=("clone",), default="clone")
    parser.add_argument("--language", default="chinese")
    parser.add_argument("--reference-audio", type=Path, required=True)
    parser.add_argument("--reference-text", required=True)
    parser.add_argument("--timbre-audio", default="",
                        help="more clips of the same person, separated by ':'; the voice is averaged over them, the way of speaking "
                             "still comes from --reference-audio. Each one delays the first sound a little")
    parser.add_argument("--speed", type=float, default=1.0, help="below 1 speaks slower; keep it between 0.9 and 1.1")
    parser.add_argument("--version", choices=tuple(WEIGHTS), default="v2ProPlus",
                        help="'v2' starts a little sooner but sounds muffled")
    parser.add_argument("--device", choices=("cpu", "mps"), default="mps")
    parser.add_argument("--streaming", choices=("yes", "no"), default="yes",
                        help="'no' finishes each clause before sending it: later first sound")
    parser.add_argument("--gpt-weights", help="fine-tuned .ckpt; it can run code, so only load files you made")
    parser.add_argument("--sovits-weights", help="fine-tuned .pth; it can run code, so only load files you made")
    args = parser.parse_args()
    reference = str(args.reference_audio.expanduser().resolve())
    timbre = [str(Path(path).expanduser().resolve()) for path in args.timbre_audio.split(os.pathsep) if path]
    if missing := [path for path in timbre if not Path(path).is_file()]:
        parser.error(f"no such timbre audio: {', '.join(missing)}")  # GPT-SoVITS itself would skip it silently
    install = args.install.expanduser().resolve()

    # GPT-SoVITS prints a lot. Keep the protocol on a private copy and send its output to stderr.
    protocol = os.fdopen(os.dup(1), "wb")
    os.dup2(2, 1)
    try:
        sys.path[:0] = [str(install), str(install / "GPT_SoVITS")]
        from tools.portable_runtime import activate
        activate(change_cwd=True)
        import numpy as np
        from GPT_SoVITS.TTS_infer_pack.TTS import TTS, TTS_Config
        gpt, sovits = WEIGHTS[args.version]
        tts = TTS(TTS_Config({"custom": {
            "bert_base_path": PRETRAINED + "chinese-roberta-wwm-ext-large", "cnhuhbert_base_path": PRETRAINED + "chinese-hubert-base",
            "device": args.device, "is_half": False, "version": args.version,
            "t2s_weights_path": args.gpt_weights or gpt, "vits_weights_path": args.sovits_weights or sovits}}))
    except Exception as exc:
        write_message(protocol, {"type": "error", "message": f"could not load the model: {exc}"})
        return 1

    streaming = args.streaming == "yes"
    language = LANGUAGES.get(args.language, args.language)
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

    def synthesise(text: str):
        spoken = 0
        for rate, samples in tts.run({
            "text": text, "text_lang": language, "ref_audio_path": reference,
            "aux_ref_audio_paths": timbre, "prompt_text": args.reference_text,
            "prompt_lang": language, "text_split_method": "cut0", "batch_size": 1, "fragment_interval": 0.0,
            "parallel_infer": False, "streaming_mode": streaming, "fixed_length_chunk": streaming, "min_chunk_length": CHUNK_TOKENS,
            "overlap_length": OVERLAP_TOKENS, "split_bucket": False, "speed_factor": args.speed, "seed": -1}):
            samples = np.asarray(samples).reshape(-1)
            if len(samples):
                yield rate, samples.astype("<i2").tobytes()
                spoken += len(samples)
                if spoken / rate > longest_s(text):
                    return

    sample_rate = 0
    try:
        for text in WARM_UP_TEXTS:
            for sample_rate, _ in synthesise(text):
                pass
    except Exception as exc:
        write_message(protocol, {"type": "error", "message": f"warm-up failed: {exc}"})
        return 1
    write_message(protocol, {"type": "ready", "sample_rate": sample_rate, "engine": "gpt-sovits",
                             "model": f"{args.version}-{args.device}", "voice": "clone"})
    threading.Thread(target=read_commands, daemon=True).start()

    while (command := commands.get()) is not None:
        utterance = int(command.get("id", 0))
        cancelled = utterance <= cancelled_up_to
        try:
            if not cancelled:
                stream = synthesise(str(command.get("text", "")))
                for _, pcm in stream:
                    if utterance <= cancelled_up_to:
                        break
                    write_message(protocol, {"type": "audio", "id": utterance}, pcm)
                stream.close()
                cancelled = utterance <= cancelled_up_to
            write_message(protocol, {"type": "done", "id": utterance, "cancelled": cancelled})
        except BrokenPipeError:
            return 0
        except Exception as exc:
            write_message(protocol, {"type": "error", "id": utterance, "message": str(exc)})
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

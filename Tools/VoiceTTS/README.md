# Voice TTS workers

Speech synthesis for the earphone voice assistant. The MoMo runtime
(`Apps/MacApp/Runtime/voice_tts.py`) starts one of these workers as a separate process
and exchanges text and audio with it over a small framed protocol, so MLX or PyTorch
never have to be installed into the runtime itself. The protocol is described at the
top of `voice_tts.py`.

| File | What it is |
|---|---|
| `qwen3_tts_worker.py` | Qwen3-TTS 0.6B on Apple Silicon (MLX): built-in speakers and cloned voices |
| `play_pcm.py` | Plays the audio on this Mac, for listening tests |
| `voices/` | Voice packs: one JSON file per voice |
| `requirements.txt` | The worker environment |

## Set up

```sh
uv venv --python 3.12 ~/.momo-voice-tts
uv pip install --python ~/.momo-voice-tts/bin/python -r Tools/VoiceTTS/requirements.txt
```

The first run downloads the model from Hugging Face (about 1 GB per model).

## Try it

Sign in to Claude Code first (`claude`), then type what you would say:

```sh
python3 Apps/MacApp/Runtime/voice_tts.py --worker-python ~/.momo-voice-tts/bin/python --play
python3 Apps/MacApp/Runtime/voice_tts.py --worker-python ~/.momo-voice-tts/bin/python \
  --voice-pack Tools/VoiceTTS/voices/vivian.json --out-dir /tmp/voice-turns
```

`--play` speaks through this Mac; `--out-dir` writes one wav per turn;
`--interrupt-after 2` barges in two seconds after the first audio of every turn.

## Runaway speech

The model sometimes fails to end a sentence and keeps babbling, most often on very short ones.
The worker therefore caps each clause at a length no normal reading reaches (`longest_s`). A
clause of up to six words is finished before it is sent and read again, up to three times, when
it hits the cap. That delays its first sound by a few tenths of a second.

## Voice packs

A pack names the engine and either a built-in speaker (`"mode": "preset"`) or a reference
clip with its exact transcript (`"mode": "clone"`). `source` and `license` say where the
voice came from and what you may do with it.

Only voices that may be redistributed belong in this folder. Keep any other pack, and its
reference audio, outside the repository and pass its path with `--voice-pack`.

## Adding an engine

Write a worker that speaks the same protocol, register it in `ENGINE_WORKER_SCRIPTS`
in `voice_tts.py`, and set `"engine"` in the voice pack. Nothing else changes.

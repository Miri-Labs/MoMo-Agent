# Voice TTS workers

Speech synthesis for the earphone voice assistant. The MoMo runtime
(`Apps/MacApp/Runtime/voice_tts.py`) starts one of these workers as a separate process
and exchanges text and audio with it over a small framed protocol, so MLX or PyTorch
never have to be installed into the runtime itself. The protocol is described at the
top of `voice_tts.py`.

| File | What it is |
|---|---|
| `qwen3_tts_worker.py` | Qwen3-TTS 0.6B on Apple Silicon (MLX): built-in speakers, cloned voices and your own fine-tuned voice |
| `gpt_sovits_worker.py` | GPT-SoVITS (PyTorch, runs on the Mac's GPU): zero-shot voices from a reference clip, or your own fine-tuned weights |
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

A fine-tuned voice ends its short sentences reliably, so it streams them like any other clause.
Finishing them first would make a reply pause wherever a short clause follows another one.

It also stops now and then in the middle of a phrase, or for a whole second at a comma. The worker
shortens every pause inside a clause to a quarter of a second (`LONGEST_PAUSE_S`).

## A fine-tuned Qwen3-TTS voice

A Base model fine-tuned on one person speaks in that person's voice without a reference clip:

```json
{
  "engine": "qwen3-tts", "mode": "trained", "language": "chinese",
  "engine_options": {"model": "/path/to/model", "temperature": "0.9"}
}
```

The folder holds the model converted for MLX plus `voice.npy`, the speaker vector used in training.

`"speed": "0.8"` in `engine_options` speaks a fifth slower at the same pitch. Training on slower
sentences instead moves the voice away from the person: likeness fell from 0.78 to 0.74, while
slowing the finished speech down kept it. Consonants and the edges of syllables keep their own
speed, since stretching them makes the pitch jump. The cost is about 0.2% of the playing time.

A 1.7B model at 8 bit leaves little spare time on a base M4. Quantising only
`talker.code_predictor` to 4 bit makes it about a sixth faster; per-layer bits go into
`quantization` in `config.json`.

## GPT-SoVITS

The worker runs with the Python of a separate GPT-SoVITS installation and needs `v2` or
`v2ProPlus` weights; later versions cannot stream on a Mac. Install it as its own README says, then
point a voice pack at the checkout:

```json
{
  "engine": "gpt-sovits", "mode": "clone", "language": "chinese",
  "reference_audio": "reference.wav", "reference_text": "The exact words spoken in it.",
  "engine_options": {"install": "/path/to/GPT-SoVITS", "version": "v2ProPlus", "device": "mps"}
}
```

`engine_options` become worker arguments. `"streaming": "no"` finishes each clause before sending
it, which makes a long clause start one to two and a half seconds late and gains little. `v2` sounds
muffled next to `v2ProPlus`. Fine-tuned weights go in
`gpt-weights` and `sovits-weights`. Those files can run code when loaded, so use only your own.

The reference clip decides how the voice speaks: a lively clip gives lively speech, a flat one flat
speech. If a lively clip costs likeness, list one or two more clips of the same person in
`timbre-audio`, separated by `:`. Fine-tuned `gpt-weights` can make speech rushed, so also try
without them.
The clip's weak syllables and unfinished sentences are copied too: choose a complete sentence that says every
word firmly. `speed` below 1 slows the voice down.

## Voice packs

A pack names the engine and either a built-in speaker (`"mode": "preset"`), a reference
clip with its exact transcript (`"mode": "clone"`) or a fine-tuned model (`"mode": "trained"`). `source` and `license` say where the
voice came from and what you may do with it.

Only voices that may be redistributed belong in this folder. Keep any other pack, and its
reference audio, outside the repository and pass its path with `--voice-pack`.

## Adding an engine

Write a worker that speaks the same protocol, register it in `ENGINE_WORKER_SCRIPTS`
in `voice_tts.py`, and set `"engine"` in the voice pack. Nothing else changes.

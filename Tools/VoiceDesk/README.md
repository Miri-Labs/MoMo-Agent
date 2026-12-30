# Voice desk bench

One local web page for trying the earphone voice assistant end to end. The earphone is connected
to this Mac, which stands in for the phone, or to the phone, which uses this Mac for the conversation.

    microphone -> wake word -> voice activity + whole-utterance recognition
               -> "has the user finished?" rules -> dialogue layer -> speech -> earphone
                                   barge-in rules watch the microphone while it talks

The page has five parts: a microphone check, wake word trials (prompted phrases and five
minutes of free talk), the built-in voices, a whole conversation, and barge-in.

## What you need

- A Python 3.12 environment with `numpy`, `sherpa-onnx`, `onnxruntime` and `sounddevice` for the bench, plus `kaldi-native-fbank` for the turn model.
- A Python environment with `mlx-audio` and `numpy` for the speech worker (`--worker-python`).
- `claude` (Claude Code) on `PATH`, signed in with a subscription. The dialogue layer runs it unmodified.
- Model files, all kept outside the repository:
  - the offline X-ASR export the phone app pins (`--asr-model`, a folder with `encoder*.int8.onnx`, `decoder*.onnx`, `joiner*.int8.onnx`, `tokens.txt`);
  - `silero_vad.onnx` (`--vad-model`);
  - a TurnSense folder with `am.mvn` and `model_int8.onnx` (`--turn-model`, optional; [brgroup/TurnSense](https://huggingface.co/brgroup/TurnSense) 1.1, Apache-2.0). Without one, only the words decide when a turn is over;
  - a wake word package (`--wakeword-model`, optional). Without one, the wake word part is skipped and a button on the page starts a conversation.

## Run

    python Tools/VoiceDesk/desk.py \
        --data-dir ~/voice-desk-data \
        --asr-model ~/models/x-asr-offline --vad-model ~/models/silero_vad.onnx \
        --wakeword-model ~/models/hey_momo \
        --worker-python ~/tts-env/bin/python

To offer other voices beside the built-in ones, add `--voice-packs DIR` (one folder per voice, see
`Tools/VoiceTTS/README.md`; `note` and `gain_db` in `voice.json` are shown and applied here) and, for
packs of another engine, `--engine-python gpt-sovits=PATH/TO/its/python`.

`--model` and `--effort` choose the dialogue model and how hard it thinks (default: Sonnet 5.6, medium).

Open <http://127.0.0.1:8765>. `--input-device` and `--output-device` take a device name or
index when the earphone is not the system default.

## Through the phone

`--phone CONFIG` makes the iPhone the microphone and speaker. The phone hears the wake word itself,
connects to this Mac over the tailnet, and hangs up when the conversation ends; the bench then waits
for the next one. The page still shows the conversation and changes the voice. Leave
`--wakeword-model` out.

`CONFIG` is a JSON file the two sides share. Keep it out of any repository:

    {"host": "<this Mac's tailnet address>", "port": 8770, "token": "<a long random string>"}

Copy the same file to the App's container as `EarphoneCapture/VoiceLink.json`. Without it, the phone
only plays its chime on the wake word; with it, the chime sounds only when the Mac is slow to answer.
The Mac has to be awake and online: when it cannot be reached, the phone plays the failure tone within
8 seconds. The messages are described at the top of `phone.py`.

### Only your own voice

The phone can check that the wake word came from you. It does so only when a folder
`EarphoneCapture/WakeVoiceprint/` in the App's container holds both files:

- `eres2netv2.onnx`, the speaker model from `Models/Speech/Speakers/`.
- `voiceprint.json`, which describes your voice. It is as private as a recording, so keep it out of any repository:

      {"mode": "observe", "threshold": 0.35, "model_sha256": "<of the model file>", "voiceprint": [<192 numbers>]}

`voiceprint` is the average of the model's normalised vectors for about 30 of your own wakes, each the
1.6 s up to the wake, recorded through the same earphone. `observe` only writes the score to
`events.jsonl`, `enforce` ignores a wake in another voice (no chime, no call), and `off` is the same as
no file. Open the App again after changing it. A wake that cannot be scored within 0.8 s gets through.

## MoMo's memory

Without these options a conversation knows nothing about the user.

- `--memory-dir DIR` reads MoMo's own notes (`USER.md`, `MEMORY.md`, `MIND.md`) from
  `~/Library/Application Support/MoMoAgent/Agent/memories` afresh for every conversation, and the text of
  the calls of the last two days. `--project-directory FILE` adds a text about the user's projects.
- `--momo-cli COMMAND` hands every finished call to MoMo in the background, through the `momo_cli.py` inside
  the App. `COMMAND` is the whole command line without a subcommand, quoted where a path has spaces:

      --momo-cli '"/Applications/MoMo Agent.app/Contents/Resources/AgentRuntime/python/bin/python3.14" -I -B "/Applications/MoMo Agent.app/Contents/Resources/AgentRuntime/Apps/MacApp/Runtime/momo_cli.py"'

A finished call becomes a message in MoMo's chat, a long one several of at most 4,000 characters: the daily
review is sure to read the chat, and the search finds it. The message says that it is only a record and asks for
"好" and nothing else. A call of only hello and goodbye is not sent. The text of each call also stays in `calls/`
under `--data-dir`, and one that could not be handed over is tried again after the next call. `events.jsonl` says
how many characters were read, never what they said.

With `--momo-cli` the dialogue model also gets five tools during the call (`voice_tools.py`):

| Tool | For | What it runs |
|---|---|---|
| `remember` | "记住……", and corrections | `remember`; the next call reads it |
| `search_memory`, `read_memory` | something said, recorded or noted before | `search-memory`, `read-memory-evidence` |
| `tell_momo` | "记一下……", "帮我查查……" | `chat`, without waiting; MoMo answers in its own window |
| `today_todos` | "今天有什么事", "我要买什么" | `today-todos` and `pim search_reminders` |

Words MoMo could not take are kept in `outbox/` under `--data-dir` and sent after a later call. Each tool has
six seconds, reminders 1.5 (macOS may be waiting for a permission); one that does not answer never ends the call. `events.jsonl` gets the name and the
milliseconds of every use, not the content. The path in `COMMAND` has to be absolute.

## The user's projects

Each of the user's projects may have a Claude Code session of its own. `--project-directory FILE` (above) is
what the assistant knows by itself. `--projects FILE` lets it write to those sessions, and to no others:

```json
[{"name": "Kite", "aliases": ["the big one"], "session_id": "session_..."}]
```

| Tool (`voice_projects.py`) | For |
|---|---|
| `ask_project` | a detail that is not in the directory: "我去问一下哦", then up to 20 s (`--project-wait`) for the answer |
| `tell_project` | an idea or an instruction; it does not wait for an answer |
| `confirm_tell` | sends what `tell_project` held back, after a yes |
| `project_answers` | what came back later |

- A message is one fixed line and the user's words. The program compares them with the recognised text of this
  call and refuses anything the user did not say. Nothing from the memory goes along.
- Flashing, powering or wiring, deleting, sending out and buying are held back: the assistant repeats the words,
  and they leave only if the very next turn is a clear yes of three characters or more. The message then says so
  in an extra line. The model names the kind, a list of words in the program catches what it misses.
- `claude --cloud SESSION -p` only delivers. The answer is read from the session's history under `~/.claude`, so
  the session has to run on this Mac. For one elsewhere the assistant says to look in the App.
- An answer that comes later, up to an hour, goes to `inbox/` under `--data-dir`. The next calls have it in their
  prompt until the user has heard it, for three days at most. It is only brought up when the talk gets there.

`--project-cli COMMAND` replaces `claude`; `Tests/AgentRuntime/fake_claude_cloud.py` is one that sends nothing.

## Whose voice it is

The bench can compare every turn with the user's voice, so that a television or somebody else in the room is not answered:

```bash
--speaker-mode observe --speaker-check "COMMAND" --speaker-threshold 0.45
```

`COMMAND` starts a local program that keeps running and gives each turn a score; `speaker_check.py` describes
what is sent back and forth. The voiceprint is that program's business, the bench never sees it.

- `observe` writes a `speaker` line per turn to `events.jsonl` (score, seconds of speech, `pass`, `fail`, `too_short` or `no_score`) and changes nothing else. Start with this to choose the threshold.
- `enforce` ignores a turn below the threshold: no answer, not in the call record, not handed to MoMo. Talking over an answer still pauses it at once; if it was someone else, the answer goes on where it stopped. Three such turns in a row (`--speaker-hang-up-after`) end the call without a word.
- A turn with less than 1.6 s of speech (`--speaker-min-seconds`) is too short to tell and goes the way of the one before it; the first of a call passes.
- When the program is missing, fails, or has no score 0.3 s after the turn ended, the turn passes. A program that stopped is started again at the next wake.

## Turn-taking

- **Hello and goodbye.** After the wake word and 0.3 s of quiet it greets the user, in words that suit the time of day. Whoever talks straight on is not greeted, only answered. After 10 s without a word it says that it is off, waits another 1.5 s and hangs up. Both can be cut off like an answer, and the dialogue model is told what was said.
- **Is the turn over?** After 0.3 s of silence the audio so far is recognised, and the turn model hears whether it sounded finished. Surely finished waits 0.7 s, in between 1.0 s, sounding unfinished 2.0 s, a trailing "那个" or "and" 3.0 s. "等一下" and "我想一想" hold for up to a minute.
- **A wait before the answer.** One short phrase, then silence: "我查一下哦" as soon as a search starts, or "稍等一下哦" when nothing has come after 1.5 s. A long search also gets a "还在查" after every 6 s of silence. A phrase is skipped when the answer has already begun. The program says it, not the model, so it starts at once. The phrases are in `rules.py`; they are spoken once per voice and kept in `phrases/` under `--data-dir`.
- **Barge-in.** Half a second of voice pauses the answer, real words end it, "嗯，对" lets it go on. After a bare "等一下" and a moment of quiet it says "你说" once, and waits.

## Privacy

Everything the bench hears is written under `--data-dir`, one folder per run: the audio of
every trial and turn, the recognised text, and the results. With `--speaker-mode enforce` the text of an
ignored turn is still written to `events.jsonl`, its audio is not kept. Keep that folder outside any
repository. The page is served on 127.0.0.1 only; with `--phone`, one more port listens on the address in
`CONFIG` and refuses any connection without its token. The only data that leaves the machine is
the recognised text and what was read from memory, sent to the dialogue model, web searches the model makes, and with
`--projects` what the user wants a project to be asked or told.

## Files

| File | What it is |
|---|---|
| `rules.py` | When the user has finished speaking (`TurnListener`) and when sound during an answer is a barge-in (`BargeInMonitor`), and whether a turn was the user's (`SpeakerGate`). No audio or model code; counted in frames so a recording replays the same way. Unit tests: `Tests/AgentRuntime/test_voice_desk_rules.py`. |
| `models.py` | The wake word detector (a Python port of the reference streaming detector, "and" rule only), Silero voice activity, X-ASR, TurnSense. |
| `audio.py` | Microphone, speaker with volume / pause / cut, and `ScriptSource`, a stand-in microphone that plays wav files on cue. |
| `phone.py` | The phone as microphone and speaker: `PhoneSource`, `PhoneSpeaker`. The other end is `MoMoVoiceLink` in `Packages/MoMoAgentKit`. Unit tests: `Tests/AgentRuntime/test_voice_desk_phone.py`. |
| `speaker_check.py` | The program that scores voices: starting it, asking it, giving up on it. Unit tests: `Tests/AgentRuntime/test_voice_desk_speaker.py`. |
| `voice_memory.py` (in `Apps/MacApp/Runtime`) | Reading MoMo's memory and handing over finished calls. Unit tests: `Tests/AgentRuntime/test_voice_memory.py`. |
| `voice_tools.py` (in `Apps/MacApp/Runtime`) | The tools above, as an MCP server Claude Code starts for each conversation. Unit tests: `Tests/AgentRuntime/test_voice_tools.py`. |
| `voice_projects.py` (in `Apps/MacApp/Runtime`) | The project tools, a second MCP server, and the inbox for late answers. Unit tests: `Tests/AgentRuntime/test_voice_projects.py`. |
| `desk.py` | State machine, web server, results. |
| `plan.json` | The phrases and steps shown on the page. |
| `page.html` | The page. |

## Running without a microphone

`--script steps.json --output-device none --exit-after-script` replays a list of steps
(`{"silence": s}`, `{"wav": path}`, `{"wait_for": "reply_done", "then_s": s}`,
`{"command": {"cmd": "conv_start"}}`) and prints the summary. This is how the conversation
and barge-in paths were first exercised, with synthetic speech as the user.

## What differs from the phone

- No echo cancellation: the bench hears whatever the earphone leaks into its microphone. Barge-in falls back on comparing the recognised words with the sentence being spoken.
- The wake word, recognition and end-of-turn rules run in Python here; on the phone they are Swift. The numbers and rules carry over, the code does not.
- Bluetooth to a Mac is not Bluetooth to an iPhone (codec, sample rate, digital silence). Treat scores and timings as a first look.

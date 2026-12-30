"""Turn-taking rules of the earphone voice assistant, with no audio or model code.

Two small state machines, both fed one 20 ms frame at a time together with a "speech" flag
from a voice activity detector, and the short phrases the program says by itself:

- `TurnListener` decides when the user has finished speaking.
- `BargeInMonitor` decides whether sound heard while the assistant talks is the user
  taking the floor.
- `PhrasePicker` chooses among phrases for the same moment, never the same one twice in a row.

Time is counted in frames, never read from a clock, so a recording replays identically.
Frames are opaque here; `transcribe` turns a list of them into text.
"""
from __future__ import annotations

from collections import deque
from collections.abc import Callable, Sequence
from dataclasses import dataclass, field
from difflib import SequenceMatcher
import random
import re
from typing import Any

FRAME_S = 0.02

HOLD_PHRASES = (
    "我想一想", "我想想", "让我想想", "让我想一下", "我想一下", "等一下", "等等", "等会儿", "稍等",
    "hold on", "wait", "let me think", "one second", "one sec", "give me a second",
)
UNFINISHED_TAILS = (
    "那个", "然后", "就是", "因为", "但是", "嗯", "呃", "所以", "还有", "比如", "或者", "而且",
    "and", "but", "so", "because", "or", "um", "uh", "like",
)
FILLERS = frozenset({"嗯", "啊", "呃", "哦", "唔", "哎", "um", "uh", "hmm", "mm", "ah", "oh"})
# Said while listening, not to take the floor. "好了" and "可以了" are left out: they mean stop.
BACKCHANNELS = (
    "原来是这样", "原来如此", "是这样啊", "这样啊", "没错", "是的", "好的", "对的", "真的", "确实", "明白", "哈哈",
    "对", "是", "好", "哇", "yeah", "yes", "right", "okay", "ok", "wow", "i see",
)
STOP_WORDS = frozenset({"停", "停停", "stop"})  # too short to pass as words, but clearly meant

WAIT_PHRASES = ("稍等一下哦。", "嗯，让我想一下。", "稍微等我一下哦。", "嗯，我想想啊。")
LOOKUP_PHRASES = ("我查一下哦。", "稍等，我查查看。", "嗯，我去搜一下。")
STILL_PHRASES = ("还在查，再等我一下哦。", "嗯，还在找呢。", "还没查完，再等一下哦。")
ASK_PHRASES = ("我去问一下哦。", "稍等，我去问问。", "嗯，我帮你问一下。")
ASK_STILL_PHRASES = ("还没回呢，再等我一下哦。", "在等回话呢，稍等哦。")
YIELD_PHRASES = ("嗯，你说。", "好，你先说。")
ANY_TIME_GREETINGS = ("嘿，哈喽哈喽！", "哈喽哈喽，我来啦！", "哎呀，你来啦！")
GREETINGS = {
    "morning": ("嘿，早上好！", "早呀早呀！", "哈喽，早上好呀！"),
    "noon": ("嘿，中午好！", "哈喽，中午好呀！"),
    "afternoon": ("嘿，下午好！", "哈喽，下午好呀！"),
    "evening": ("嘿，晚上好！", "哈喽，晚上好呀！"),
    "night": ("嘿，还没睡呀？", "哈喽，这么晚还没睡呀？"),
}
GOODBYE_PHRASES = ("那我先溜啦！", "我可能暂时先跑啦！", "那我先撤啦，回头聊！", "我先跑啦，有事再喊我哦！")

_LATIN_WORD = re.compile(r"[A-Za-z0-9']+")
_CJK = re.compile(r"[\u3400-\u9fff]")
_NOT_TEXT = re.compile(r"[^A-Za-z0-9'\u3400-\u9fff]+")


def part_of_day(hour: int) -> str:
    """The key into `GREETINGS` for an hour of the local clock."""
    for part, begins in (("night", 23), ("evening", 18), ("afternoon", 13), ("noon", 11), ("morning", 5)):
        if hour >= begins:
            return part
    return "night"


def tokens(text: str) -> list[str]:
    """Lower-cased Latin words and single CJK characters, in order."""
    return [m.group(0).lower() for m in re.finditer(r"[A-Za-z0-9']+|[\u3400-\u9fff]", text)]


def _normalized(text: str) -> str:
    return _NOT_TEXT.sub(" ", text).strip().lower()


def _ends_with(text: str, phrase: str) -> bool:
    """True when `text` ends with `phrase` on a word boundary (Latin) or at all (CJK)."""
    if not text.endswith(phrase):
        return False
    if _CJK.search(phrase):
        return True
    before = text[: len(text) - len(phrase)]
    return not before or not (before[-1].isascii() and before[-1].isalnum())


def _without_trailing_fillers(text: str) -> str:
    while filler := next((word for word in FILLERS if _ends_with(text, word)), None):
        text = text[: len(text) - len(filler)].rstrip()
    return text


@dataclass(frozen=True)
class EndpointConfig:
    """Starting values agreed in design; tune them from use."""

    min_wait_s: float = 1.0
    max_wait_s: float = 3.0
    hold_wait_s: float = 60.0
    short_tokens: int = 2          # fewer tokens than this counts as "not finished"
    probe_after_s: float = 0.3     # silence before the pause is transcribed
    vad_lag_s: float = 0.2         # the speech flag falls this long after the voice stops (more in noise)
    no_speech_s: float = 10.0      # nobody spoke: the conversation is over
    pre_roll_s: float = 0.5        # audio kept from before the speech flag rose; 0.3 lost first syllables
    restart_after_s: float = 1.5   # a longer pause starts a new piece of audio
    # Used only with a turn model, which hears whether the sentence sounds finished (0 to 1).
    quick_wait_s: float = 0.7      # it surely sounds finished
    doubt_wait_s: float = 2.0      # it sounds unfinished; below max_wait_s, as the model errs more than the words
    sure_finished: float = 0.8
    sure_unfinished: float = 0.2


def required_silence(
    text: str, config: EndpointConfig = EndpointConfig(), finished: float | None = None,
) -> tuple[float, str]:
    """How long the user must stay silent before `text` counts as a finished turn, and why.

    `finished` is the turn model's probability that the voice sounded finished. Asking for time
    always wins; a trailing "那个" gives way when the voice clearly ended there ("我要那个。").
    """
    spoken = _normalized(text)
    held = _without_trailing_fillers(spoken)  # "我想一想，呃" still asks for time
    for phrase in HOLD_PHRASES:
        if _ends_with(held, phrase):
            return config.hold_wait_s, f"hold:{phrase}"
    sure = finished is not None and finished >= config.sure_finished
    for tail in UNFINISHED_TAILS:
        if _ends_with(spoken, tail):
            return (config.min_wait_s, "finished") if sure else (config.max_wait_s, f"unfinished:{tail}")
    if len(tokens(text)) < config.short_tokens:
        return config.max_wait_s, "unfinished:short"
    if sure:
        return min(config.quick_wait_s, config.min_wait_s), "finished:voice"
    if finished is not None and finished < config.sure_unfinished:
        return max(config.doubt_wait_s, config.min_wait_s), "unfinished:voice"
    return config.min_wait_s, "finished"


@dataclass(frozen=True)
class TurnEvent:
    """`kind` is one of speech_started, paused, resumed, discarded, done, no_speech."""

    kind: str
    text: str = ""
    reason: str = ""
    required_s: float = 0.0
    silence_s: float = 0.0
    speech_s: float = 0.0
    frames: tuple[Any, ...] = ()
    finished: float | None = None  # the turn model's probability, when there is one


class TurnListener:
    """Collects one user turn and reports when it is finished.

    At each pause the audio so far is transcribed once (`probe_after_s` into the pause) and
    `required_silence` says how long to keep waiting, helped by `sounds_finished` when a turn
    model is given. Speech that transcribes to nothing is dropped as noise. After "done" the
    listener is spent; make a new one for the next turn.
    """

    def __init__(
        self,
        transcribe: Callable[[Sequence[Any]], str],
        config: EndpointConfig = EndpointConfig(),
        sounds_finished: Callable[[Sequence[Any]], float] | None = None,
    ) -> None:
        self._transcribe = transcribe
        self._sounds_finished = sounds_finished
        self._config = config
        self._pre_roll: deque[Any] = deque(maxlen=max(1, round(config.pre_roll_s / FRAME_S)))
        self._piece: list[Any] = []       # audio not yet folded into `_done_text`
        self._all: list[Any] = []         # every frame of the turn, for the record
        self._done_text = ""
        self._piece_text = ""
        self._in_speech = False
        self._heard = False
        self._probed = False
        self._pause_frames = 0
        self._idle_frames = 0
        self._speech_frames = 0
        self._required = (config.min_wait_s, "finished")
        self._probability: float | None = None
        self._finished = False

    def seed(self, frames: Sequence[Any], *, in_speech: bool, voice_s: float) -> None:
        """Start from audio already captured (speech that interrupted the assistant)."""
        self._piece = list(frames)
        self._all = list(frames)
        self._heard = bool(frames)
        self._in_speech = in_speech
        self._speech_frames = round(voice_s / FRAME_S)

    @property
    def text(self) -> str:
        return (self._done_text + self._piece_text).strip()

    def feed(self, frame: Any, is_speech: bool) -> list[TurnEvent]:
        events: list[TurnEvent] = []
        if self._finished:
            return events
        if is_speech:
            if not self._in_speech:
                self._in_speech = True
                if self._heard:
                    paused_s = self._pause_frames * FRAME_S
                    if paused_s > self._config.restart_after_s and self._probed:
                        self._done_text += self._piece_text
                        self._piece, self._piece_text = [], ""
                    events.append(TurnEvent("resumed", silence_s=paused_s))
                else:
                    self._piece = list(self._pre_roll)
                    self._all.extend(self._pre_roll)
                    events.append(TurnEvent("speech_started"))
                self._heard, self._probed = True, False
            self._pause_frames = 0
            self._speech_frames += 1
            self._piece.append(frame)
            self._all.append(frame)
            return events
        self._in_speech = False
        if not self._heard:
            self._pre_roll.append(frame)
            self._idle_frames += 1
            if self._idle_frames * FRAME_S >= self._config.no_speech_s:
                self._idle_frames = 0
                events.append(TurnEvent("no_speech", silence_s=self._config.no_speech_s))
            return events
        self._piece.append(frame)
        self._all.append(frame)
        self._pause_frames += 1
        silence_s = self._pause_frames * FRAME_S + self._config.vad_lag_s
        if not self._probed and silence_s >= self._config.probe_after_s:
            self._probed = True
            self._piece_text = self._transcribe(self._piece).strip() if self._piece else ""
            if not self.text:
                self._reset_after_noise()
                return [TurnEvent("discarded", silence_s=silence_s)]
            self._probability = self._sounds_finished(self._piece) if self._sounds_finished else None
            self._required = required_silence(self.text, self._config, self._probability)
            events.append(TurnEvent(
                "paused", self.text, self._required[1], self._required[0], silence_s,
                self._speech_frames * FRAME_S, tuple(self._all), self._probability,
            ))
        if self._probed and silence_s >= self._required[0]:
            self._finished = True
            events.append(TurnEvent(
                "done", self.text, self._required[1], self._required[0], silence_s,
                self._speech_frames * FRAME_S, tuple(self._all), self._probability,
            ))
        return events

    def _reset_after_noise(self) -> None:
        self._piece, self._all, self._piece_text = [], [], ""
        self._heard = self._probed = False
        self._pause_frames = self._speech_frames = 0
        self._pre_roll.clear()


def is_echo(heard: str, spoken: str, *, share: float = 0.6) -> bool:
    """True when most of what the microphone heard is text the assistant is saying.

    Single words scattered over a long answer prove nothing: "等一下" is not an echo of
    "一整只鸡，冷水下锅". A short text has to appear in the answer whole.
    """
    heard_tokens, spoken_tokens = tokens(heard), tokens(spoken)
    if not heard_tokens or not spoken_tokens:
        return False
    matcher = SequenceMatcher(a=heard_tokens, b=spoken_tokens, autojunk=False)
    if len(heard_tokens) <= 4:
        return matcher.find_longest_match().size == len(heard_tokens)
    matched = sum(block.size for block in matcher.get_matching_blocks() if block.size > 1)
    return matched / len(heard_tokens) >= share


def has_words(text: str, *, minimum: int = 2) -> bool:
    """True when `text` holds real words, not only fillers such as "嗯"."""
    return len([token for token in tokens(text) if token not in FILLERS]) >= minimum


def is_wake_tail(text: str) -> bool:
    """True when nothing was said after the wake word but its own last syllables ("MoMo", "嗯")."""
    return len(set(tokens(text)) - FILLERS) < 2


def is_backchannel(text: str) -> bool:
    """True when `text` only shows that the user is listening ("嗯嗯，对，是的")."""
    rest = _normalized(text)
    if not rest:
        return False
    for word in sorted((*BACKCHANNELS, *FILLERS), key=len, reverse=True):
        rest = re.sub(rf"\b{word}\b" if word.isascii() else word, " ", rest)
    return not rest.strip()


@dataclass
class SpeakerGate:
    """Whether the turns of one call are the user's, from how much each sounds like them.

    A turn too short to tell goes the way of the one before it. Without a score, a turn passes:
    a broken check must not leave the user talking to nobody.
    """

    threshold: float
    min_seconds: float
    rejected: int = 0   # turns in a row that were someone else's

    def judge(self, speech_s: float, score: float | None) -> str:
        """One of pass, fail, too_short, no_score; `rejected` says whether the turn counts as someone else's."""
        if score is None:
            result, mine = "no_score", True
        elif speech_s < self.min_seconds:
            result, mine = "too_short", self.rejected == 0
        else:
            mine = score >= self.threshold
            result = "pass" if mine else "fail"
        self.rejected = 0 if mine else self.rejected + 1
        return result


class PhrasePicker:
    """Goes through the phrases in random order, never the same one twice in a row."""

    def __init__(self, phrases: Sequence[str], rng: random.Random | None = None) -> None:
        self._phrases = tuple(phrases)
        self._rng = rng or random.Random()
        self._left: list[str] = []
        self._last: str | None = None

    def next(self) -> str:
        if not self._left:
            self._left = self._rng.sample(self._phrases, len(self._phrases))
            if len(self._left) > 1 and self._left[-1] == self._last:
                self._left.reverse()
        self._last = self._left.pop()
        return self._last


@dataclass(frozen=True)
class BargeInConfig:
    """The six steps noted on 2026-12-22; echo cancellation is outside this code."""

    pause_after_s: float = 0.5     # continuous voice before the assistant stops
    gap_s: float = 0.2             # a gap this short does not break "continuous"
    decide_after_s: float = 1.5    # voice still going: decide on what was said so far
    settle_s: float = 0.3          # silence that ends the sound being judged
    pre_roll_s: float = 0.3        # audio kept from before the speech flag rose
    lead_in_s: float = 1.0         # a short sound this long before more speech belongs to it ("等等，…")
    echo_share: float = 0.6
    min_words: int = 2


@dataclass(frozen=True)
class BargeInEvent:
    """`kind` is one of duck, unduck, pause, resume, interrupt."""

    kind: str
    text: str = ""
    reason: str = ""
    voice_s: float = 0.0
    frames: tuple[Any, ...] = ()
    in_speech: bool = False


@dataclass
class BargeInMonitor:
    """Watches the microphone while the assistant talks.

    Any voice lowers the volume. Half a second of it pauses the assistant. Once the voice
    stops (or after `decide_after_s`) it is transcribed: real words that are neither the
    assistant's own sentence nor a "嗯，对" interrupt it; anything else lets it carry on.
    """

    transcribe: Callable[[Sequence[Any]], str]
    spoken_text: Callable[[], str]
    config: BargeInConfig = field(default_factory=BargeInConfig)
    _frames: list[Any] = field(default_factory=list)
    _recent: list[Any] = field(default_factory=list)
    _lead_in: list[Any] = field(default_factory=list)
    _lead_in_quiet: int = 0
    _voice_frames: int = 0
    _gap_frames: int = 0
    _state: str = "idle"           # idle, ducked, paused, ignoring

    @property
    def judging(self) -> bool:
        """Sound was just heard that may still turn out to be an interruption ("等等，…")."""
        return self._state in {"ducked", "paused"} or bool(self._lead_in)

    def feed(self, frame: Any, is_speech: bool) -> list[BargeInEvent]:
        if self._state == "ignoring":      # after an echo: wait for quiet before listening again
            if not is_speech:
                self._gap_frames += 1
                if self._gap_frames * FRAME_S >= self.config.settle_s:
                    self._clear()
            else:
                self._gap_frames = 0
            return []
        if self._state == "idle":
            if not is_speech:
                self._recent = [*self._recent, frame][-max(1, round(self.config.pre_roll_s / FRAME_S)):]
                if self._lead_in:
                    self._lead_in.append(frame)
                    self._lead_in_quiet += 1
                    if self._lead_in_quiet * FRAME_S >= self.config.lead_in_s:
                        self._lead_in = []
                return []
            before = self._lead_in or self._recent
            self._state, self._frames, self._voice_frames, self._gap_frames = "ducked", [*before, frame], 1, 0
            self._recent, self._lead_in = [], []
            return [BargeInEvent("duck")]
        self._frames.append(frame)
        if is_speech:
            self._voice_frames += 1
            self._gap_frames = 0
        else:
            self._gap_frames += 1
        voice_s = self._voice_frames * FRAME_S
        gap_s = self._gap_frames * FRAME_S
        events: list[BargeInEvent] = []
        if self._state == "ducked":
            if gap_s > self.config.gap_s and voice_s < self.config.pause_after_s:
                lead_in = self._frames[-round(3 * self.config.lead_in_s / FRAME_S):]
                quiet = self._gap_frames
                self._clear()
                self._lead_in, self._lead_in_quiet = lead_in, quiet
                return [BargeInEvent("unduck", reason="short", voice_s=voice_s)]
            if voice_s < self.config.pause_after_s:
                return []
            self._state = "paused"
            events.append(BargeInEvent("pause", voice_s=voice_s))
        if gap_s < self.config.settle_s and voice_s < self.config.decide_after_s:
            return events
        text = self.transcribe(self._frames).strip()
        if is_echo(text, self.spoken_text(), share=self.config.echo_share):
            reason = "echo"
        elif is_backchannel(text):
            reason = "backchannel"
        elif "".join(tokens(text)) not in STOP_WORDS and not has_words(text, minimum=self.config.min_words):
            reason = "no_words"
        else:
            frames, in_speech = tuple(self._frames), is_speech
            self._clear()
            return [*events, BargeInEvent("interrupt", text, "words", voice_s, frames, in_speech)]
        self._frames, self._voice_frames, self._gap_frames = [], 0, 0
        self._state = "ignoring" if is_speech else "idle"
        return [*events, BargeInEvent("resume", text, reason, voice_s)]

    def _clear(self) -> None:
        self._state, self._frames, self._voice_frames, self._gap_frames = "idle", [], 0, 0

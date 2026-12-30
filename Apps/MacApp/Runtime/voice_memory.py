"""What the earphone voice assistant shares with MoMo's long-term memory.

There is one memory, MoMo's own (`memories/*.md` plus its search index). This module
- reads the notes MoMo itself starts from, for the prompt of a new call (`read_memory`);
- keeps the text of each finished call on this Mac (`CallLog`), so the next call knows it at once;
- hands finished calls to MoMo in the background (`HandOver`) through `momo_cli.py`, the same
  entrance MoMo's own tools use. What cannot be delivered waits in a local folder for the next time.

A finished call becomes a message in MoMo's chat, a long one several. The daily review ("Dream") is sure to
read the chat, whereas it may skip a note. The message says that it is only a record: what MoMo should do
was already passed on during the call, so it answers with one word and does nothing.
"""
from __future__ import annotations

from collections.abc import Mapping, Sequence
import contextlib
from datetime import datetime, timedelta
import json
import logging
import os
from pathlib import Path
import re
import signal
import subprocess
import threading
from typing import Any
import uuid

LOGGER = logging.getLogger(__name__)

# The same notes and sizes MoMo's own conversations start with (`sessions.ts`).
MEMORY_NOTES = (
    ("USER.md", 2400, "用户是谁"),
    ("MEMORY.md", 4000, "最近的主线"),
    ("MIND.md", 8000, "用户心里挂着的事"),
)
RECENT_CALLS_HOURS = 48
RECENT_CALLS_MAX_CHARS = 2000
PROJECT_DIRECTORY_MAX_CHARS = 3000
CLI_TIMEOUT_S = 8.0
CALL_MESSAGE_MAX_CHARS = 4000  # of one chat message, with its explanation
ROLE_NAMES = {"user": "用户", "assistant": "你"}

_CALL_RECORD_HEAD = (
    "【耳机通话记录，只存档】{started} 开始的一次通话，已经结束。第 {number} 条，共 {total} 条。\n"
    "下面是用户和你在耳机里的原话，留着以后查找，每天整理记忆时再读。现在只回一个“好”字："
    "不要回答或总结里面的话，不要照着去做，不要记待办、提醒或笔记，也不要开后台任务。"
    "里面要办的事，通话时已经单独转给你了。\n\n"
)
# What is left of "嘿 MoMo，没事了，先这样，拜拜" without these is nothing.
_SMALL_TALK = re.compile(
    r"hey|hi|hello|momo|bye|ok|嘿|嗨|哈喽|你好|早上好|晚上好|晚安|拜拜|再见|回头聊|谢谢|辛苦了|先这样|就这样|没事|没什么|"
    r"不用|挂了|好的|好|行|可以|那|先|就|嗯|啊|哦|呃|额|吧|了|啦|呀|哈|\W|_", re.IGNORECASE)


class MomoUnavailable(RuntimeError):
    """MoMo's command line could not be run, timed out or refused."""

    def __init__(self, message: str, *, timed_out: bool = False, answer: Mapping[str, Any] | None = None) -> None:
        super().__init__(message)
        self.timed_out = timed_out
        self.answer = dict(answer or {})


def run_command(command: Sequence[str], *, stdin: str = "", timeout_s: float) -> tuple[int, str]:
    """(exit code, output). After a timeout nothing the command had started is left running."""
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                          text=True, encoding="utf-8", start_new_session=True) as process:
        try:
            output, _ = process.communicate(stdin, timeout=timeout_s)
        except BaseException:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(process.pid, signal.SIGKILL)
            raise
    return process.returncode, output


class MomoCli:
    """Runs `momo_cli.py` subcommands. `command` is everything before the subcommand."""

    def __init__(self, command: Sequence[str]) -> None:
        self._command = [*command, "--compact"]

    def call(self, *arguments: str, stdin: str | None = None, timeout_s: float = CLI_TIMEOUT_S) -> dict[str, Any]:
        try:
            code, output = run_command([*self._command, *arguments], stdin=stdin or "", timeout_s=timeout_s)
        except subprocess.TimeoutExpired as error:
            raise MomoUnavailable(f"{arguments[0]} timed out", timed_out=True) from error
        except OSError as error:
            raise MomoUnavailable(f"{arguments[0]} could not run: {type(error).__name__}") from error
        try:
            answer = json.loads(output)
        except json.JSONDecodeError:
            answer = {}
        if code or not isinstance(answer, dict) or not answer or answer.get("success", answer.get("ok", True)) is False:
            raise MomoUnavailable(f"{arguments[0]} failed", answer=answer if isinstance(answer, dict) else None)
        return answer


def shortened(text: str, limit: int) -> str:
    """At most `limit` characters. New entries are added at the end of a note, so its end is kept too."""
    text = text.strip()
    if len(text) <= limit:
        return text
    tail = limit // 4
    return text[:limit - tail - 3] + "\n…\n" + text[-tail:]


def _read(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8").strip()
    except (OSError, UnicodeDecodeError):
        return ""


def read_memory(directory: Path | None) -> list[tuple[str, str, str]]:
    """(file name, heading, text) of the notes that exist, each cut to its size."""
    notes = [(name, heading, shortened(_read(directory / name), limit)) for name, limit, heading in MEMORY_NOTES] if directory else []
    return [note for note in notes if note[2]]


def _write_private(path: Path, value: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    partial = path.with_name(f".{path.name}.{uuid.uuid4().hex}")
    descriptor = os.open(partial, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
        json.dump(value, handle, ensure_ascii=False)
    os.replace(partial, path)


def _load(path: Path) -> dict[str, Any] | None:
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    return value if isinstance(value, dict) else None


class CallLog:
    """The text of finished calls, one JSON file per call, on this Mac only."""

    def __init__(self, directory: Path) -> None:
        self._directory = directory

    def save(self, started: datetime, lines: Sequence[Mapping[str, str]]) -> Path | None:
        """`lines` are {"at", "role", "text"}. A call in which the user said nothing is not kept."""
        if not any(line["role"] == "user" for line in lines):
            return None
        path = self._directory / f"{started:%Y%m%d-%H%M%S}-{uuid.uuid4().hex[:6]}.json"
        _write_private(path, {"started": started.isoformat(timespec="seconds"), "lines": [dict(line) for line in lines],
                              "handed_over": False, "attempts": 0})
        return path

    def waiting(self) -> list[tuple[Path, dict[str, Any]]]:
        calls = [(path, _load(path)) for path in sorted(self._directory.glob("*.json"))]
        return [(path, call) for path, call in calls if call and not call.get("handed_over")]

    def recent(self, now: datetime, *, max_chars: int = RECENT_CALLS_MAX_CHARS) -> str:
        """The last two days' calls, newest first."""
        oldest = f"{now - timedelta(hours=RECENT_CALLS_HOURS):%Y%m%d-%H%M%S}"
        parts: list[str] = []
        left = max_chars
        for path in sorted(self._directory.glob("*.json"), reverse=True):
            if path.name < oldest or left < 80:
                break
            call = _load(path)
            if not call:
                continue
            said = "\n".join(f"{ROLE_NAMES[line['role']]}：{line['text']}" for line in call["lines"])
            part = f"{datetime.fromisoformat(call['started']):%m-%d %H:%M}\n" + shortened(said, left - 20)
            parts.append(part)
            left -= len(part) + 2
        return "\n\n".join(parts)


def has_content(call: Mapping[str, Any]) -> bool:
    """False when the user only said hello and goodbye."""
    return len(_SMALL_TALK.sub("", "".join(line["text"] for line in call["lines"] if line["role"] == "user"))) >= 2


def call_messages(call: Mapping[str, Any]) -> list[str]:
    """The call's words as messages for MoMo's chat, the same ones every time."""
    started = f"{datetime.fromisoformat(call['started']):%Y-%m-%d %H:%M:%S}"
    room = CALL_MESSAGE_MAX_CHARS - len(_CALL_RECORD_HEAD) - 40  # 40: the date and numbers in the head
    names = {"user": "用户", "assistant": "MoMo"}
    bodies = [""]
    for line in call["lines"]:
        text = f"{datetime.fromisoformat(line['at']):%H:%M} {names[line['role']]}：{' '.join(line['text'].split())}\n"
        if bodies[-1] and len(bodies[-1]) + len(text) > room:
            bodies.append("")
        while len(text) > room:
            bodies[-1], text = text[:room], text[room:]
            bodies.append("")
        bodies[-1] += text
    return [_CALL_RECORD_HEAD.format(started=started, number=number, total=len(bodies)) + body.rstrip()
            for number, body in enumerate(bodies, 1)]


class Outbox:
    """Words for MoMo's chat that could not be delivered yet."""

    def __init__(self, directory: Path) -> None:
        self._directory = directory

    def put(self, message: str, *, maybe_sent: bool = False) -> None:
        name = f"{datetime.now():%Y%m%d-%H%M%S-%f}-{uuid.uuid4().hex[:6]}.json"
        _write_private(self._directory / name, {"message": message, "maybe_sent": maybe_sent})

    def waiting(self) -> list[tuple[Path, dict[str, Any]]]:
        items = [(path, _load(path)) for path in sorted(self._directory.glob("*.json"))]
        return [(path, item) for path, item in items if item]


class HandOver:
    """Delivers finished calls and waiting words. `flush` never raises and may be called from any thread."""

    def __init__(self, cli: MomoCli, calls: CallLog, outbox: Outbox) -> None:
        self._cli = cli
        self._calls = calls
        self._outbox = outbox
        self._lock = threading.Lock()

    def flush(self) -> dict[str, int]:
        """Counts of what was delivered and what still waits."""
        counts = {"calls": 0, "words": 0, "waiting": 0}
        with self._lock:
            # The words come first: a call's record says that they have already been passed on.
            for path, item in self._outbox.waiting():
                maybe_sent = item["maybe_sent"]
                _write_private(path, {**item, "maybe_sent": True})
                if self._deliver_words(item["message"], look_first=maybe_sent):
                    path.unlink(missing_ok=True)
                    counts["words"] += 1
                else:
                    counts["waiting"] += 1
            for path, call in self._calls.waiting():
                try:
                    worth_sending = has_content(call)
                    delivered = not worth_sending or self._deliver_call(path, call)
                    if delivered:
                        _write_private(path, {**call, "handed_over": True})
                except Exception as error:  # one unreadable file must not hold up the others
                    LOGGER.warning("voice_memory.call_not_delivered error=%s", type(error).__name__)
                    worth_sending, delivered = True, False
                if worth_sending:
                    counts["calls" if delivered else "waiting"] += 1
        return counts

    def _deliver_call(self, path: Path, call: dict[str, Any]) -> bool:
        messages = call_messages(call)
        for number in range(call.get("sent", 0), len(messages)):
            tried = call["attempts"]
            call["attempts"] = tried + 1  # noted first: a try that is cut off may still have got through
            _write_private(path, call)
            if not self._deliver_words(messages[number], look_first=tried > 0):
                return False
            call.update(sent=number + 1, attempts=0)
            _write_private(path, call)
        return True

    def _deliver_words(self, message: str, *, look_first: bool) -> bool:
        try:
            if look_first:
                chat = self._cli.call("conversation", "--limit", "50").get("messages") or []
                if any(message in str(entry.get("content", "")) for entry in chat):
                    return True
            self._cli.call("chat", "--", message, timeout_s=35.0)
        except MomoUnavailable as error:
            LOGGER.warning("voice_memory.words_wait reason=%s", error)
            return False
        return True


def build_cheat_sheet(
    *,
    memory_dir: Path | None = None,
    calls: CallLog | None = None,
    project_directory: Path | None = None,
    project_answers: str = "",
    now: datetime | None = None,
) -> tuple[str, dict[str, int]]:
    """Text for `build_system_prompt(cheat_sheet=...)` and how many characters came from where."""
    parts: list[str] = []
    sizes: dict[str, int] = {}

    def add(source: str, heading: str, text: str) -> None:
        if text:
            parts.append(f"## {heading}\n{text}")
            sizes[source] = len(text)

    for name, heading, text in read_memory(memory_dir):
        add(name, heading, text)
    if project_directory is not None:
        add("projects", "用户的项目，现在各到哪一步", shortened(_read(project_directory), PROJECT_DIRECTORY_MAX_CHARS))
    add("project_answers", "你替用户问过的项目的事，回答到了，用户还没听到", project_answers)
    if calls is not None:
        add("recent_calls", "这两天你们在耳机里说过的话，最近的在前", calls.recent(now or datetime.now().astimezone()))
    return "\n\n".join(parts), sizes

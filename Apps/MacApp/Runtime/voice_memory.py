"""What the earphone voice assistant shares with MoMo's long-term memory.

There is one memory, MoMo's own (`memories/*.md` plus its search index). This module
- reads the notes MoMo itself starts from, for the prompt of a new call (`read_memory`);
- keeps the text of each finished call on this Mac (`CallLog`), so the next call knows it at once;
- hands finished calls to MoMo in the background (`HandOver`) through `momo_cli.py`, the same
  entrance MoMo's own tools use. What cannot be delivered waits in a local folder for the next time.

A finished call becomes a section of a weekly Markdown note, `voice-calls/YYYY-Www.md`: the
note search finds it, the daily review sees the note in its list, and unlike a chat message it
starts no answer and no notification. One note a week keeps the calls from crowding other notes
out of MoMo's "recently updated" lists.
"""
from __future__ import annotations

from collections.abc import Mapping, Sequence
import contextlib
from datetime import datetime, timedelta
import json
import logging
import os
from pathlib import Path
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
CALL_NOTE_MAX_CHARS = 30_000  # MoMo refuses to add more than 32,000 at a time
ROLE_NAMES = {"user": "用户", "assistant": "你"}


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


def note_section(call: Mapping[str, Any]) -> tuple[str, str]:
    """(heading, Markdown) of one call in the weekly note."""
    started = datetime.fromisoformat(call["started"])
    heading = f"## {started:%Y-%m-%d %H:%M:%S} 耳机通话"
    names = {"user": "用户", "assistant": "MoMo"}
    lines = [f"- {datetime.fromisoformat(line['at']):%m-%d %H:%M} {names[line['role']]}：{' '.join(line['text'].split())}"
             for line in call["lines"]]
    body = "\n".join(lines)
    if len(body) > CALL_NOTE_MAX_CHARS:
        body = shortened(body, CALL_NOTE_MAX_CHARS)
    return heading, f"{heading}\n{body}"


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
            for path, call in self._calls.waiting():
                tried = call["attempts"]
                call["attempts"] = tried + 1  # noted first: a try that is cut off may still have got through
                _write_private(path, call)
                try:
                    call["handed_over"] = self._deliver_call(call, look_first=tried > 0)
                except Exception as error:  # one unreadable file must not hold up the others
                    LOGGER.warning("voice_memory.call_not_delivered error=%s", type(error).__name__)
                if call["handed_over"]:
                    _write_private(path, call)
                counts["calls" if call["handed_over"] else "waiting"] += 1
            for path, item in self._outbox.waiting():
                maybe_sent = item["maybe_sent"]
                _write_private(path, {**item, "maybe_sent": True})
                if self._deliver_words(item["message"], look_first=maybe_sent):
                    path.unlink(missing_ok=True)
                    counts["words"] += 1
                else:
                    counts["waiting"] += 1
        return counts

    def _deliver_call(self, call: Mapping[str, Any], *, look_first: bool) -> bool:
        heading, section = note_section(call)
        year, week, _ = datetime.fromisoformat(call["started"]).isocalendar()
        note = f"voice-calls/{year}-W{week:02d}.md"
        try:
            if look_first:  # the last try may have got through after all
                try:
                    if heading in str(self._cli.call("notebook", "read", "--path", note).get("content", "")):
                        return True
                except MomoUnavailable:
                    pass  # no such note yet
            self._cli.call("notebook", "write", "--path", note, "--mode", "append", "--content", "-",
                           "--title", f"耳机通话原话 {year} 年第 {week} 周（用户和 MoMo 的对话记录，整理记忆时请读）", stdin=section)
        except MomoUnavailable as error:
            if "deleted by user" in str(error.answer.get("error", "")):
                return True  # the user removed this week's note: do not bring it back
            LOGGER.warning("voice_memory.call_waits reason=%s", error)
            return False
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

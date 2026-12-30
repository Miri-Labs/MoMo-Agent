"""Asking the user's projects, and passing words on to them, from the earphone.

    python voice_projects.py --projects FILE --heard FILE --inbox DIR [--claude COMMAND] [--wait SECONDS]

Each project is run by a Claude Code session of its own. This is a Model Context Protocol server
(see `voice_tools.py`) that may send a message to the sessions listed in FILE, and to no others:

    [{"name": "...", "aliases": ["what the user calls it"], "session_id": "session_..."}]

A sent message counts as the user's own word, so the model does not get to write it. It has to
repeat what the user said in this call, and that is checked against the recognised text
(`HeardTurns`, written by the program that runs the call). Flashing or powering hardware, deleting,
sending things out and buying wait until the user has said yes in the turn right after.

`claude --cloud SESSION -p WORDS` only delivers. The answer is read from the session's own history
file, so it can be had only from sessions that run on this Mac. A second process waits for it and
puts it into the inbox (`Inbox`), because the call may be over by then.
"""
from __future__ import annotations

import argparse
from collections.abc import Mapping, Sequence
from dataclasses import dataclass
from datetime import datetime, timedelta
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import threading
import time
from typing import Any
import uuid

from voice_memory import _load, _write_private, run_command, shortened
from voice_tools import Toolbox, ToolFailed, _text, _tool, serve

SERVER_NAME = "projects"
WAIT_S = 20.0           # how long the user waits on the earphone for an answer
WATCH_S = 3600.0        # how long an answer is waited for after that
SEND_TIMEOUT_S = 10.0
POLL_S = 0.2
ANSWER_MAX_CHARS = 3000
KEEP_DAYS = 3           # an answer nobody asked about again is not brought up for ever
MESSAGE_HEAD = "[MoMo 耳机转达] 她在耳机里说的原话："
MESSAGE_CONFIRMED = "她已在耳机里口头确认"

# What the user has to say yes to first. The model says which kind it is; these words catch what it misses.
RISKS = {
    "烧录、上电、接线": r"烧录|烧写|烧进|烧到|刷固件|刷机|刷进|上电|通电|断电|供电|接线|接上|插上|焊|\bflash",
    "删东西": r"删|清空|清掉|清理|抹掉|格式化|移除|覆盖|\bdelete|\bremove|\brm\b",
    "往外发": r"发邮件|邮件|发出去|发给|发到|发布|公开|投稿|提交给|寄|\bpublish|\bemail|\bpost\b",
    "买东西": r"买|下单|付款|付钱|订购|订阅|续费|充值|\bbuy\b|\border\b",
}
NO_RISK = "都不是"
_QUESTION = re.compile(r"吗|呢|没有|了没|多少|什么|怎么|哪|几|谁|是不是|[？?]")
_REQUEST = re.compile(r"把|帮|请|让|可以|能不能|可不可以|去")
_NO = re.compile(r"不|别|没|先|等|算了|取消|停|但|改|换|\bno\b|don't|wait|stop", re.IGNORECASE)
_NOT_NO = re.compile(r"没问题|没错|没事|不错")
_YES = re.compile(r"对|好|可以|行|是|确认|转|发|没问题|没错|没事|\byes|\bok|\bsure|go ahead", re.IGNORECASE)
_FILLER = re.compile(r"[嗯啊哦呃诶哎呀吧了的]")
YES_MIN_CHARS = 3       # one syllable is easily misheard


@dataclass(frozen=True)
class Project:
    name: str
    aliases: tuple[str, ...]
    session_id: str

    @property
    def label(self) -> str:
        return self.name + (f"（也叫{'、'.join(self.aliases)}）" if self.aliases else "")


def load_projects(path: Path) -> list[Project]:
    """The sessions that may be written to. An entry that is not complete is left out."""
    try:
        entries = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return []
    projects = []
    for entry in entries if isinstance(entries, list) else []:
        if (isinstance(entry, dict) and str(entry.get("name") or "").strip()
                and re.fullmatch(r"(session|cse)_[A-Za-z0-9]+", str(entry.get("session_id")))):
            aliases = tuple(str(alias).strip() for alias in entry.get("aliases") or [] if str(alias).strip())
            projects.append(Project(str(entry["name"]).strip(), aliases, entry["session_id"]))
    return projects


def plain(text: str) -> str:
    """Only letters, digits and characters, to compare words whatever their punctuation."""
    return "".join(char for char in text.casefold() if char.isalnum())


class HeardTurns:
    """What the user said in this call, turn by turn, as it was recognised."""

    def __init__(self, path: Path) -> None:
        self._path = path

    def clear(self) -> None:
        self._path.unlink(missing_ok=True)

    def add(self, text: str) -> None:
        _write_private(self._path, {"turns": [*self.read(), text]})

    def read(self) -> list[str]:
        return (_load(self._path) or {}).get("turns", [])


def risk_of(words: str) -> str | None:
    return next((risk for risk, pattern in RISKS.items() if re.search(pattern, words, re.IGNORECASE)), None)


def says_yes(words: str) -> bool:
    return bool(_YES.search(words)) and not _NO.search(_NOT_NO.sub("", words))


# ---- the other session -------------------------------------------------------------------


class NotSent(RuntimeError):
    def __init__(self, message: str, *, timed_out: bool = False) -> None:
        super().__init__(message)
        self.timed_out = timed_out


def send(command: Sequence[str], session_id: str, message: str) -> None:
    try:
        code, _ = run_command([*command, "--cloud", session_id, "-p", message, "--output-format", "text"], timeout_s=SEND_TIMEOUT_S)
    except subprocess.TimeoutExpired as error:
        raise NotSent("timed out", timed_out=True) from error
    except OSError as error:
        raise NotSent(f"could not run: {type(error).__name__}") from error
    if code:
        raise NotSent(f"exit {code}")


def claude_dir() -> Path:
    return Path(os.environ.get("CLAUDE_CONFIG_DIR") or Path.home() / ".claude")


def history_file(session_id: str) -> Path | None:
    """The history of a session that is running on this Mac."""
    key = session_id.partition("_")[2]
    for path in (claude_dir() / "sessions").glob("*.json"):
        running = _load(path) or {}
        if str(running.get("bridgeSessionId")).partition("_")[2] == key:
            return next((claude_dir() / "projects").glob(f"*/{running.get('sessionId')}.jsonl"), None)
    return None


class AnswerReader:
    """Finds a message in a history file that is being written, and the answer to it: what the turn ends with."""

    def __init__(self, path: Path, offset: int, message: str) -> None:
        self._path = path
        self._offset = offset
        self._message = plain(message)  # the session may see it indented
        self._arrived = False

    def poll(self) -> str | None:
        with self._path.open("rb") as handle:
            handle.seek(self._offset)
            for line in handle:
                if not line.endswith(b"\n"):
                    break
                self._offset += len(line)
                if (answer := self._take(line)) is not None:
                    return answer
        return None

    def _take(self, line: bytes) -> str | None:
        try:
            entry = json.loads(line)
        except ValueError:
            return None
        if not isinstance(entry, dict) or entry.get("isSidechain"):
            return None
        message = entry.get("message") or {}
        if entry.get("type") == "user":
            self._arrived |= self._message in plain(_plain_content(message.get("content")))
        elif entry.get("type") == "attachment":  # it came while the session was busy
            self._arrived |= self._message in plain(_plain_content((entry.get("attachment") or {}).get("prompt")))
        elif entry.get("type") == "assistant" and self._arrived and message.get("stop_reason") in {"end_turn", "stop_sequence"}:
            return _plain_content(message.get("content")).strip() or None
        return None


def _plain_content(content: Any) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(str(block.get("text") or "") for block in content if isinstance(block, dict) and block.get("type") == "text")
    return ""


# ---- questions and their answers ---------------------------------------------------------


class Inbox:
    """Questions that were asked for the user, one JSON file each, until the user has heard the answer."""

    def __init__(self, directory: Path) -> None:
        self._directory = directory

    def put(self, project: str, words: str, message: str, history: Path, offset: int) -> Path:
        path = self._directory / f"{datetime.now():%m%d%H%M%S}{uuid.uuid4().hex[:3]}.json"
        _write_private(path, {"project": project, "words": words, "message": message, "history": str(history),
                              "offset": offset, "asked": datetime.now().astimezone().isoformat(timespec="seconds"), "answer": None})
        return path

    def waiting(self) -> list[tuple[str, dict[str, Any]]]:
        """(number, question) of all that the user has not heard an answer to, oldest first."""
        items = []
        for path in sorted(self._directory.glob("*.json")):
            item = _load(path)
            if item and datetime.fromisoformat(item["asked"]) > datetime.now().astimezone() - timedelta(days=KEEP_DAYS):
                items.append((path.stem, item))
        return items

    def heard(self, number: str) -> None:
        if number.isalnum():
            (self._directory / f"{number}.json").unlink(missing_ok=True)

    def sheet(self) -> str:
        """The answers that have come, for the prompt of a call."""
        return "\n\n".join(described(number, item) for number, item in self.waiting() if item["answer"])


def described(number: str, item: Mapping[str, Any]) -> str:
    asked = f"编号 {number}，{datetime.fromisoformat(item['asked']):%m-%d %H:%M} 替用户问了【{item['project']}】：“{item['words']}”。"
    return asked + (f"\n回答：{shortened(item['answer'], ANSWER_MAX_CHARS)}" if item["answer"] else "还没回。")


def watch(path: Path, *, seconds: float = WATCH_S) -> None:
    """Wait for the answer to one question and write it into its inbox file."""
    item = _load(path)
    if item is None:
        return
    reader = AnswerReader(Path(item["history"]), item["offset"], item["message"])
    ends = time.monotonic() + seconds
    while time.monotonic() < ends and path.exists():
        if (answer := reader.poll()) is not None:
            _write_private(path, {**item, "answer": answer})
            return
        time.sleep(POLL_S)


# ---- the tools ---------------------------------------------------------------------------


@dataclass(frozen=True)
class Pending:
    """Words that go out only after a yes. `turn` is how many turns the user had spoken by then."""

    project: Project
    words: str
    turn: int


class ProjectTools(Toolbox):
    def __init__(self, projects: Sequence[Project], heard: HeardTurns, inbox: Inbox, *,
                 claude: Sequence[str] = ("claude",), wait_s: float = WAIT_S) -> None:
        self._projects = projects
        self._heard = heard
        self._inbox = inbox
        self._claude = claude
        self._wait_s = wait_s
        self._pending: Pending | None = None
        self._cut_off = threading.Event()
        names = {"type": "string", "description": "哪个项目。只有这几个：" + "；".join(project.label for project in projects)
                 + "。用户说的不在里面，就照用户说的填，不要挑一个像的"}
        words = _text("用户在这次通话里说的原话，一字不差地照抄，不改写、不总结、不补充")
        self.tools = (
            _tool("ask_project", "替用户去问一个项目的会话，等它回答。只在用户问的细节你手头的资料里没有时用。", {
                "project": names, "words": words}, ["project", "words"]),
            _tool("tell_project", "把用户的一个点子或者一句交代转给一个项目的会话，不等回答。", {
                "project": names, "words": words,
                "kind": {"type": "string", "enum": [*RISKS, NO_RISK], "description": "用户交代的事属于哪一类"},
            }, ["project", "words", "kind"]),
            _tool("confirm_tell", "tell_project 说要先复述的那句话，用户刚刚用一整句话答应了：现在转。", {}),
            _tool("project_answers", "以前替用户问的话，现在回了没有。资料里那段“替用户问过的”讲给用户了，也用它划掉。", {
                "told": {"type": "array", "items": {"type": "string"}, "description": "已经讲给用户的那几条的编号"}}),
        )

    def cancel(self) -> None:
        self._cut_off.set()

    def _project(self, name: str) -> Project:
        for project in self._projects:
            if plain(name) in {plain(known) for known in (project.name, *project.aliases)}:
                return project
        known = "；".join(project.label for project in self._projects)
        raise ToolFailed(f"没有叫“{name}”的项目，什么都没发。认识的有：{known}。跟用户直说不认识这个；像是听错了名字，就问一句是不是它。")

    def _said(self, words: str) -> str:
        """The words, once it is clear that the user said them."""
        said = plain("".join(self._heard.read()))
        if len(plain(words)) < 2 or plain(words) not in said:
            raise ToolFailed("没发：这不是用户的原话。从用户这次通话说过的话里一字不差地照抄一段，再试一次。")
        return words.strip()

    def _hold(self, project: Project, words: str, risk: str) -> str:
        self._pending = Pending(project, words, len(self._heard.read()))
        return (f"还没转：这属于“{risk}”，要用户先点头。现在跟用户复述：要转给【{project.name}】的是“{words}”，问转不转，"
                "请用户说一整句，比如“对，转过去”。用户答应了再用 confirm_tell。")

    def _send(self, project: Project, message: str) -> None:
        try:
            send(self._claude, project.session_id, message)
        except NotSent as error:
            raise ToolFailed("不确定转到了没有。跟用户直说，请用户去看一眼。" if error.timed_out
                             else "没转成，那边连不上。跟用户直说没转过去。") from error

    def _tell_project(self, project: str, words: str, kind: str = NO_RISK) -> str:
        target, words, self._pending = self._project(project), self._said(words), None
        risk = kind if kind in RISKS else risk_of(words)
        if risk is not None:
            return self._hold(target, words, risk)
        self._send(target, f"{MESSAGE_HEAD}\n{words}")
        return f"转给【{target.name}】了。"

    def _confirm_tell(self) -> str:
        pending, turns = self._pending, self._heard.read()
        if pending is None:
            raise ToolFailed("没有等着转的话，什么都没转。")
        self._pending = None
        answer = turns[-1] if len(turns) == pending.turn + 1 else ""
        if not says_yes(answer):
            raise ToolFailed("没转：用户没有接着答应。跟用户说没转；还要转就从 tell_project 重新来。")
        if len(_FILLER.sub("", plain(answer))) < YES_MIN_CHARS:
            self._pending = Pending(pending.project, pending.words, len(turns))
            raise ToolFailed("还没转：用户答得太短，怕听错。请用户说一整句，比如“对，转过去”。")
        self._send(pending.project, f"{MESSAGE_HEAD}\n{pending.words}\n{MESSAGE_CONFIRMED}")
        return f"转给【{pending.project.name}】了。"

    def _ask_project(self, project: str, words: str) -> str:
        target, words = self._project(project), self._said(words)
        risk = risk_of(words)
        if risk is not None and (_REQUEST.search(words) or not _QUESTION.search(words)):
            return self._hold(target, words, risk)
        message = f"{MESSAGE_HEAD}\n{words}"
        self._cut_off.clear()
        history = history_file(target.session_id)
        if history is None:
            self._send(target, message)
            return "问过去了，但那个会话不在这台电脑上，回答拿不到。跟用户说：问过去了，回答要到 App 里看。"
        path = self._inbox.put(target.name, words, message, history, history.stat().st_size)
        try:
            self._send(target, message)
        except ToolFailed:
            path.unlink(missing_ok=True)
            raise
        # On its own, so that it outlives this call.
        subprocess.Popen([sys.executable, "-B", str(Path(__file__).resolve()), "--watch", str(path)], start_new_session=True,
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        ends = time.monotonic() + self._wait_s
        while time.monotonic() < ends and not self._cut_off.is_set():
            item = _load(path) or {}
            if item.get("answer"):
                self._inbox.heard(path.stem)
                return f"【{target.name}】的回答（挑要紧的，用两三句口语讲）：\n{shortened(item['answer'], ANSWER_MAX_CHARS)}"
            time.sleep(POLL_S)
        return "还没回。跟用户说：还没回，问到了我记着。"

    def _project_answers(self, told: Sequence[str] = ()) -> str:
        for number in told:
            self._inbox.heard(str(number))
        waiting = self._inbox.waiting()
        for number, item in waiting:
            if item["answer"]:
                self._inbox.heard(number)
        return "\n\n".join(described(number, item) for number, item in waiting) or "没有别的了。"


def server_config(projects: Path, heard: Path, inbox: Path, claude: str, wait_s: float) -> dict[str, dict[str, Any]]:
    """`DialogueConfig.mcp_servers` for a conversation that may write to the projects."""
    return {SERVER_NAME: {"command": sys.executable,
                          "args": ["-B", str(Path(__file__).resolve()), "--projects", str(projects), "--heard", str(heard),
                                   "--inbox", str(inbox), "--claude", claude, "--wait", str(wait_s)]}}


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="The user's projects as tools for the earphone voice assistant.")
    parser.add_argument("--projects", type=Path, help="JSON list of the sessions that may be written to")
    parser.add_argument("--heard", type=Path, help="file with what the user said in this call")
    parser.add_argument("--inbox", type=Path, help="folder for questions and answers the user has not heard yet")
    parser.add_argument("--claude", default="claude", help="command line of Claude Code")
    parser.add_argument("--wait", type=float, default=WAIT_S, help="seconds the user waits for an answer")
    parser.add_argument("--watch", type=Path, help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    if args.watch is not None:
        watch(args.watch)
        return 0
    if not (args.projects and args.heard and args.inbox):
        parser.error("--projects, --heard and --inbox are needed")
    sys.stdin.reconfigure(encoding="utf-8")
    sys.stdout.reconfigure(encoding="utf-8")
    serve(ProjectTools(load_projects(args.projects), HeardTurns(args.heard), Inbox(args.inbox),
                       claude=shlex.split(args.claude), wait_s=args.wait), sys.stdin, sys.stdout)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

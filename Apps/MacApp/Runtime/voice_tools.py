"""The few things the earphone voice assistant can do in MoMo's memory while it talks.

    python voice_tools.py --momo-cli COMMAND --outbox DIR

A Model Context Protocol server on stdin/stdout (one JSON-RPC message per line), started by the
Claude Code process of each conversation. Every tool is one or two calls of `momo_cli.py`; there is
no second memory. Answers are short plain text, because someone is waiting on the earphone, and a
failure is an ordinary answer, so that no error text is ever read out.
"""
from __future__ import annotations

import argparse
from collections.abc import Callable, Mapping, Sequence
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import shlex
import sys
import threading
from typing import Any, TextIO

from voice_memory import MomoCli, MomoUnavailable, Outbox

SERVER_NAME = "momo"
TOOL_TIMEOUT_S = 6.0
REMINDERS_TIMEOUT_S = 1.5  # macOS may be asking for permission on a screen nobody looks at
READ_MAX_CHARS = 3000
READ_BEFORE_CHARS = 800  # a found passage is read again with this much of what comes before it
NO_ANSWER = "没有反应，这次没有结果。"


def _tool(name: str, description: str, properties: Mapping[str, Any], required: Sequence[str] = ()) -> dict[str, Any]:
    return {"name": name, "description": description,
            "inputSchema": {"type": "object", "properties": dict(properties), "required": list(required)}}


def _text(description: str) -> dict[str, str]:
    return {"type": "string", "description": description}


TOOLS = (
    _tool("remember", "把一件事写进长期记忆，或者改掉其中写错、过时的一处。只在用户明确要求记住，或者纠正你的时候用。", {
        "text": _text("要记的内容：一句完整的话，不靠上下文也看得懂，日期写成具体的几月几号"),
        "about": {"type": "string", "enum": ["user", "memory"],
                  "description": "user：用户是什么样的人、习惯和偏好；memory：事情、项目、约定。默认 memory"},
        "replaces": _text("纠正时填：资料里要被换掉的原文，一字不差。它在“用户是谁”那段里时 about 填 user，在“最近的主线”里时填 memory；"
                          "在别处的不填，直接把正确的说法记成新的一条"),
    }, ["text"]),
    _tool("search_memory", "在记忆、笔记、录音、聊天和以前的耳机通话里找一件事。", {
        "query": _text("要找的词，两三个关键词就够，用空格隔开"),
        "other_words": {"type": "array", "items": {"type": "string"}, "description": "同一件事的别的说法，最多三个"},
    }, ["query"]),
    _tool("read_memory", "读 search_memory 找到的某一段的前后文。只在那一段没说完、而答案可能就在旁边时用。", {
        "id": _text("search_memory 给的 id"), "revision": _text("search_memory 给的 revision"),
        "offset": {"type": "integer", "description": "search_memory 给的 offset"},
    }, ["id", "revision", "offset"]),
    _tool("tell_momo", "把用户的话转给后台的 MoMo：让它记一件要办的事，或者去查、去做需要时间的事。结果会出现在 MoMo 里，不会马上回来。", {
        "words": _text("用户这次说的整句原话，不改写、不总结、不只截一半"),
        "context": _text("原话里的“这个”“那件事”指什么，一句话。原话自己就清楚时不填"),
    }, ["words"]),
    _tool("today_todos", "今天的待办和提醒事项里还没做完的，包括要买的东西。", {}),
)


class ToolFailed(RuntimeError):
    """The tool did not do what was asked; the message is what the model is told."""


class Toolbox:
    """Tools by name: `_NAME` takes the model's arguments and returns the text for the model."""

    tools: Sequence[Mapping[str, Any]] = ()

    def cancel(self) -> None:
        """The answer the running tools were for has been cut off."""

    def call(self, name: str, arguments: Mapping[str, Any]) -> tuple[str, bool]:
        """The text for the model, and whether the tool did its work."""
        tool: Callable[..., str] | None = getattr(self, f"_{name}", None) if name in {tool["name"] for tool in self.tools} else None
        if tool is None:
            return "没有这个工具。", False
        try:
            return tool(**arguments), True
        except ToolFailed as failure:
            return str(failure), False
        except (TypeError, ValueError):
            return "参数不对。", False
        except MomoUnavailable:
            return NO_ANSWER, False


class MemoryTools(Toolbox):
    tools = TOOLS

    def __init__(self, cli: MomoCli, outbox: Outbox) -> None:
        self._cli = cli
        self._outbox = outbox
        self._reminders_hang = False

    def _remember(self, text: str, about: str = "memory", replaces: str = "") -> str:
        target = ("remember", "--target", "user" if about == "user" else "memory")
        try:
            if replaces.strip():
                self._cli.call(*target, "--action", "patch", f"--old-text={replaces}", f"--new-text={text}", timeout_s=TOOL_TIMEOUT_S)
            else:
                self._cli.call(*target, "--action", "add", "--", text, timeout_s=TOOL_TIMEOUT_S)
        except MomoUnavailable as error:
            entries = error.answer.get("current_entries")
            if replaces.strip() and isinstance(entries, list):
                current = "\n".join(str(entry) for entry in entries)[:READ_MAX_CHARS]
                raise ToolFailed(f"没改成：没有找到要换掉的原文。现在记着的是：\n{current}\n"
                                 "从里面照抄原文再试一次；没有相关的，就不填 replaces，记成新的一条。") from error
            raise ToolFailed("没记上。可以用 tell_momo 把原话转给 MoMo 记。") from error
        return "记下了，下次通话就知道。"

    def _search_memory(self, query: str, other_words: Sequence[str] = ()) -> str:
        others = [item for words in list(other_words)[:3] for item in ("--alternative-query", str(words))]
        matches = self._cli.call("search-memory", "--limit", "5", *others, "--", query, timeout_s=TOOL_TIMEOUT_S).get("matches") or []
        if not matches:
            return "没有找到。"
        return "\n\n".join(self._passage(match) for match in matches)

    @staticmethod
    def _passage(match: Mapping[str, Any]) -> str:
        text = " ".join(str(match.get("text") or "").split())
        where = match.get("path") or match.get("title") or match.get("kind") or ""
        when = match.get("created_at_local") or ""
        more = f"\n（只是一段，读前后文：id={match.get('id')} revision={match.get('revision')} offset={match.get('offset', 0)}）"
        return f"【{where} {when}】".replace(" 】", "】") + text + (more if match.get("truncated") else "")

    def _read_memory(self, id: str, revision: str, offset: int = 0) -> str:
        answer = self._cli.call("read-memory-evidence", "--revision", revision, "--offset", str(max(0, int(offset) - READ_BEFORE_CHARS)),
                                "--limit", str(READ_MAX_CHARS), "--", id, timeout_s=TOOL_TIMEOUT_S)
        return str(answer.get("text") or "") or "没有内容。"

    def _tell_momo(self, words: str, context: str = "") -> str:
        message = f"【耳机里说的】{words.strip()}" + (f"\n（说的是：{context.strip()}）" if context.strip() else "")
        try:
            self._cli.call("chat", "--", message, timeout_s=TOOL_TIMEOUT_S)
        except MomoUnavailable as error:
            self._outbox.put(message, maybe_sent=error.timed_out)
            raise ToolFailed("MoMo 现在没应。话已经存好，等它在了会自动转过去，不用再转一次。") from error
        return "已经转给 MoMo 了。"

    def _today_todos(self) -> str:
        def todos() -> list[str]:
            answer = self._cli.call("today-todos", "list", "--open-only", timeout_s=TOOL_TIMEOUT_S)
            return [" ".join(str(item[key]) for key in ("title", "detail", "due") if item.get(key)) for item in answer.get("todos") or []]

        def reminders() -> list[str]:
            if self._reminders_hang:
                raise MomoUnavailable("reminders are not asked again in this call")
            try:
                answer = self._cli.call("pim", "search_reminders", "--args-json",
                                        '{"query":"","status":"incomplete","limit":30}', timeout_s=REMINDERS_TIMEOUT_S)
            except MomoUnavailable as error:
                self._reminders_hang = error.timed_out
                raise
            return [" ".join(str(item[key]) for key in ("title", "due") if item.get(key)) for item in answer.get("items") or []]

        with ThreadPoolExecutor(2) as pool:
            lists = [("MoMo 的今日待办", pool.submit(todos)), ("提醒事项", pool.submit(reminders))]
        parts = []
        for heading, pending in lists:
            try:
                items = pending.result()
            except MomoUnavailable:
                parts.append(f"{heading}：这次没读到")
                continue
            parts.append(f"{heading}：" + ("；".join(items) if items else "没有"))
        return "\n".join(parts)


def serve(tools: Toolbox, lines: TextIO, out: TextIO) -> None:
    """Answer requests until the other side closes the pipe. Tool calls may run at the same time."""
    lock = threading.Lock()

    def reply(request_id: Any, **body: Any) -> None:
        with lock:
            out.write(json.dumps({"jsonrpc": "2.0", "id": request_id, **body}, ensure_ascii=False) + "\n")
            out.flush()

    def run(request_id: Any, params: Mapping[str, Any]) -> None:
        text, done = tools.call(str(params.get("name")), params.get("arguments") or {})
        reply(request_id, result={"content": [{"type": "text", "text": text}], "isError": not done})

    with ThreadPoolExecutor(4) as pool:
        for line in lines:
            try:
                message = json.loads(line)
            except json.JSONDecodeError:
                continue
            method, request_id = message.get("method"), message.get("id")
            params = message.get("params") or {}
            if request_id is None:  # a notification
                if method == "notifications/cancelled":
                    tools.cancel()
                continue
            if method == "initialize":
                reply(request_id, result={"protocolVersion": params.get("protocolVersion", "2025-06-18"),
                                          "capabilities": {"tools": {}}, "serverInfo": {"name": "momo-voice", "version": "1"}})
            elif method == "tools/list":
                reply(request_id, result={"tools": list(tools.tools)})
            elif method == "tools/call":
                pool.submit(run, request_id, params)
            elif method == "ping":
                reply(request_id, result={})
            else:
                reply(request_id, error={"code": -32601, "message": "Method not found"})


def server_config(momo_cli: str, outbox: Path) -> dict[str, dict[str, Any]]:
    """`DialogueConfig.mcp_servers` for a conversation that may use these tools."""
    return {SERVER_NAME: {"command": sys.executable,
                          "args": ["-B", str(Path(__file__).resolve()), "--momo-cli", momo_cli, "--outbox", str(outbox)]}}


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="MoMo's memory as tools for the earphone voice assistant.")
    parser.add_argument("--momo-cli", required=True, help="command line of momo_cli.py without a subcommand")
    parser.add_argument("--outbox", type=Path, required=True, help="folder for words MoMo could not take yet")
    args = parser.parse_args(argv)
    sys.stdin.reconfigure(encoding="utf-8")
    sys.stdout.reconfigure(encoding="utf-8")
    serve(MemoryTools(MomoCli(shlex.split(args.momo_cli)), Outbox(args.outbox)), sys.stdin, sys.stdout)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

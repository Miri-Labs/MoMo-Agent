"""Stands in for `momo_cli.py` in the voice tests: same arguments and answers, a folder instead of MoMo.

`python fake_momo_cli.py FOLDER --compact SUBCOMMAND ...`. Files in FOLDER steer it:
`down` (the App is not running), `slow` (it hangs), `half` (it does the work, then hangs),
`asking` (macOS is asking whether it may read the reminders).
"""
import json
from pathlib import Path
import subprocess
import sys
import time

folder = Path(sys.argv[1])
arguments = [item for item in sys.argv[2:] if item not in ("--compact", "--")]
command, rest = arguments[0], arguments[1:]
with (folder / "asked.jsonl").open("a", encoding="utf-8") as handle:
    handle.write(json.dumps(arguments, ensure_ascii=False) + "\n")


def option(name: str, default: str = "") -> str:
    for item in rest:
        if item.startswith(f"{name}="):
            return item.partition("=")[2]
    return rest[rest.index(name) + 1] if name in rest else default


def answer(value: dict, code: int = 0) -> None:
    if (folder / "half").exists():
        time.sleep(30)
    print(json.dumps(value, ensure_ascii=False))
    raise SystemExit(code)


if (folder / "slow").exists():
    time.sleep(30)
chat = folder / "chat.txt"
if command == "notebook":
    note = folder / option("--path")
    if rest[0] == "read":
        if not note.exists():
            answer({"success": False, "error": "Note not found"})
        answer({"success": True, "content": note.read_text(encoding="utf-8")})
    if (folder / "down").exists():
        answer({"error": "not ready"}, 1)
    if (folder / "deleted").exists():
        answer({"success": False, "error": "Note 'x' was deleted by user; do not recreate it."})
    note.parent.mkdir(parents=True, exist_ok=True)
    before = note.read_text(encoding="utf-8") if note.exists() else f"# {option('--title')}"
    note.write_text(f"{before}\n\n{sys.stdin.read()}", encoding="utf-8")
    answer({"success": True, "changed": True})
elif command == "chat":
    if (folder / "down").exists():
        answer({"error": "MoMo 本地服务尚未初始化"}, 1)
    with chat.open("a", encoding="utf-8") as handle:
        handle.write(rest[0] + "\0")
    answer({"ok": True, "run_id": "run-1"})
elif command == "conversation":
    said = chat.read_text(encoding="utf-8").split("\0")[:-1] if chat.exists() else []
    answer({"messages": [{"role": "user", "content": item} for item in said]})
elif command == "remember":
    note = folder / {"user": "USER.md", "memory": "MEMORY.md"}[option("--target", "memory")]
    before = note.read_text(encoding="utf-8") if note.exists() else ""
    if option("--action") == "patch":
        if option("--old-text") not in before:
            answer({"success": False, "error": "No entry matched", "current_entries": before.split("\n§\n")})
        note.write_text(before.replace(option("--old-text"), option("--new-text")), encoding="utf-8")
    else:
        note.write_text(before + ("\n§\n" if before else "") + rest[-1], encoding="utf-8")
    answer({"success": True})
elif command == "search-memory":
    found = [{"id": f"note:{path.name}", "kind": "note", "revision": "r1", "path": path.name, "text": path.read_text(encoding="utf-8"),
              "truncated": False, "score": 1.0}
             for path in sorted(folder.rglob("*.md")) if rest[-1] in path.read_text(encoding="utf-8")]
    answer({"method": "bm25", "queries": [rest[-1]], "matches": found, "has_more": False})
elif command == "read-memory-evidence":
    answer({"id": rest[-1], "text": "整段原文", "has_more": False})
elif command == "today-todos":
    answer({"ok": True, "day": "2026-01-05", "todos": [{"id": 1, "title": "买牛奶", "detail": "", "due": "", "status": "confirmed"}]})
elif command == "pim":
    if (folder / "asking").exists():
        subprocess.run(["sleep", "30"])
    answer({"ok": True, "items": [{"id": "x", "title": "买灯泡", "completed": False}], "count": 1})
answer({"error": f"unknown {command}"}, 2)

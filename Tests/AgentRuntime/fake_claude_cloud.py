"""Stands in for `claude --cloud SESSION -p WORDS` in the voice tests: it delivers, and says nothing of the answer.

`python fake_claude_cloud.py FOLDER --cloud SESSION -p WORDS ...`. FOLDER is a Claude Code folder
(`CLAUDE_CONFIG_DIR`). What was sent goes to `sent.jsonl`. If `answer.txt` exists, the session
writes it into its history after the seconds in `delay.txt`. With `down` nothing can be sent.
"""
import json
from pathlib import Path
import subprocess
import sys
import time

folder = Path(sys.argv[1])


def entry(kind: str, content: object, stop: str | None = None) -> str:
    return json.dumps({"type": kind, "message": {"role": kind, "content": content, "stop_reason": stop}}, ensure_ascii=False) + "\n"


if sys.argv[2] == "answer":
    history, message = Path(sys.argv[3]), sys.argv[4]
    delay = folder / "delay.txt"
    with history.open("a", encoding="utf-8", buffering=1) as handle:
        handle.write(entry("user", "Another Claude session sent a message:\n" + "\n".join(f"    {line}" for line in message.split("\n"))))
        handle.write(entry("assistant", [{"type": "text", "text": "我先看一下记录。"}], "tool_use"))
        handle.write(entry("assistant", [{"type": "tool_use", "name": "Bash"}], "tool_use"))
        time.sleep(float(delay.read_text()) if delay.exists() else 0)
        handle.write(entry("assistant", [{"type": "text", "text": (folder / "answer.txt").read_text(encoding="utf-8")}], "end_turn"))
    raise SystemExit

session, message = sys.argv[sys.argv.index("--cloud") + 1], sys.argv[sys.argv.index("-p") + 1]
if (folder / "down").exists():
    raise SystemExit("Error: failed to send message to cloud session")
with (folder / "sent.jsonl").open("a", encoding="utf-8") as handle:
    handle.write(json.dumps([session, message], ensure_ascii=False) + "\n")
running = [json.loads(path.read_text()) for path in (folder / "sessions").glob("*.json")]
for item in running:
    if item["bridgeSessionId"] == session and (folder / "answer.txt").exists():
        history = next((folder / "projects").glob(f"*/{item['sessionId']}.jsonl"))
        subprocess.Popen([sys.executable, __file__, str(folder), "answer", str(history), message], start_new_session=True,
                         stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
print("Sent to cloud session.")

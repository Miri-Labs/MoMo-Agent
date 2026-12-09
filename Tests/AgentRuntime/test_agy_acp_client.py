"""Unit & stdio integration tests for AgyAcpClient and client-side permission policies."""
from __future__ import annotations

import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Apps/MacApp/Runtime"))
sys.path.insert(0, str(ROOT / "Apps/MacApp/Context"))

from backends.agy.acp_client import (
    AcpProcessExitedError,
    AcpRpcError,
    AcpTimeoutError,
    AgyAcpClient,
    DenyAllPolicy,
    ReadOnlyPolicy,
    ScopedWorktreePolicy,
    format_escalations_as_momo_choices,
)

# Self-contained fake ACP v1 JSON-RPC 2.0 stdio server used across client tests.
FAKE_ACP_SERVER_CODE = r'''
import json, os, sys, threading, time

sessions = {}
cancelled = set()
perm_counter = 0
write_lock = threading.Lock()
pending_perms = {}

def emit(obj):
    with write_lock:
        sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
        sys.stdout.flush()

def request_permission(sid, tool_call):
    global perm_counter
    perm_counter += 1
    pid = f"perm-{perm_counter}"
    ev = threading.Event()
    box = {}
    pending_perms[pid] = (ev, box)
    emit({
        "jsonrpc": "2.0",
        "id": pid,
        "method": "session/request_permission",
        "params": {
            "sessionId": sid,
            "toolCall": tool_call,
            "options": [
                {"optionId": "allow", "name": "Allow", "kind": "allow_once"},
                {"optionId": "deny", "name": "Deny", "kind": "reject_once"},
            ],
        },
    })
    ev.wait(timeout=10.0)
    resp = box.get("response") or {}
    outcome = ((resp.get("result") or {}).get("outcome") or {})
    return outcome.get("outcome") == "selected" and outcome.get("optionId") == "allow"

def handle_prompt(rid, params):
    sid = params["sessionId"]
    sess = sessions.get(sid, {})
    text = " ".join(b.get("text", "") for b in (params.get("prompt") or []) if isinstance(b, dict))

    # Emit a deliberate malformed non-JSON frame if requested to test framing resilience.
    if "EMIT_MALFORMED" in text:
        with write_lock:
            sys.stdout.write("not valid json frame\n")
            sys.stdout.flush()

    if "CRASH_NOW" in text:
        os._exit(2)

    if "RPC_ERROR" in text:
        emit({"jsonrpc": "2.0", "id": rid, "error": {"code": -32000, "message": "quota_exceeded: usage limit reached"}})
        return

    if "HANG_FOREVER" in text:
        for _ in range(200):
            if sid in cancelled:
                cancelled.discard(sid)
                emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "cancelled"}})
                return
            time.sleep(0.05)
        emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
        return

    if "ASK_PERM:" in text:
        spec = json.loads(text.split("ASK_PERM:", 1)[1].strip())
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "tc-1",
                    "name": spec.get("name", "run_command"),
                    "kind": spec.get("kind", "execute"),
                    "title": spec.get("title", "test tool"),
                    "args": spec.get("args", {}),
                    "status": "in_progress",
                },
            },
        })
        allowed = request_permission(sid, spec)
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": "tc-1",
                    "name": spec.get("name", "run_command"),
                    "kind": spec.get("kind", "execute"),
                    "title": spec.get("title", "test tool"),
                    "args": spec.get("args", {}),
                    "status": "completed" if allowed else "failed",
                },
            },
        })
        reply = f"PERM_RESULT={'ALLOW' if allowed else 'DENY'}"
    else:
        reply = f"MODEL={sess.get('model','')}|SYS={sess.get('sys','')}|ECHO={text}"

    emit({
        "jsonrpc": "2.0",
        "method": "session/update",
        "params": {
            "sessionId": sid,
            "update": {
                "sessionUpdate": "agent_message_chunk",
                "content": {"type": "text", "text": reply},
            },
        },
    })
    emit({
        "jsonrpc": "2.0",
        "id": rid,
        "result": {
            "stopReason": "end_turn",
            "usage": {"inputTokens": 42, "outputTokens": 12, "totalTokens": 54},
        },
    })

for raw in sys.stdin:
    raw = raw.strip()
    if not raw:
        continue
    msg = json.loads(raw)
    if "id" in msg and ("result" in msg or "error" in msg):
        entry = pending_perms.pop(msg["id"], None)
        if entry:
            ev, box = entry
            box["response"] = msg
            ev.set()
        continue
    method = msg.get("method")
    rid = msg.get("id")
    params = msg.get("params") or {}
    if method == "initialize":
        emit({
            "jsonrpc": "2.0",
            "id": rid,
            "result": {
                "protocolVersion": 1,
                "agentInfo": {"name": "Fake ACP", "version": "1.0.0"},
                "agentCapabilities": {"loadSession": True, "_meta": {"antigravity": {"systemPrompt": {"append": True}}}},
            },
        })
    elif method == "session/new":
        sid = f"sess-{len(sessions) + 1}"
        sys_append = (((params.get("_meta") or {}).get("antigravity") or {}).get("systemPrompt") or {}).get("append", "")
        sessions[sid] = {"cwd": params.get("cwd", ""), "sys": sys_append, "model": "default-model"}
        emit({"jsonrpc": "2.0", "id": rid, "result": {"sessionId": sid}})
    elif method == "session/set_model":
        sid = params["sessionId"]
        if params.get("modelId") == "force-fallback-high":
            emit({"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "method not found"}})
        else:
            sessions[sid]["model"] = params["modelId"]
            emit({"jsonrpc": "2.0", "id": rid, "result": {}})
    elif method == "session/set_config_option":
        sid = params["sessionId"]
        if params.get("configId") == "model":
            sessions[sid]["model"] = params["value"]
        elif params.get("configId") == "thought_level":
            sessions[sid]["model"] = f"{sessions[sid]['model']}-{params['value']}"
        emit({"jsonrpc": "2.0", "id": rid, "result": {}})
    elif method == "session/resume":
        sid = params["sessionId"]
        if sid in sessions:
            emit({"jsonrpc": "2.0", "id": rid, "result": {"sessionId": sid}})
        else:
            emit({"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "resume unsupported"}})
    elif method == "session/load":
        sid = params["sessionId"]
        sessions.setdefault(sid, {"cwd": params.get("cwd", ""), "sys": "loaded", "model": "loaded-model"})
        emit({"jsonrpc": "2.0", "id": rid, "result": {"sessionId": sid}})
    elif method == "session/close":
        sessions.pop(params.get("sessionId"), None)
        emit({"jsonrpc": "2.0", "id": rid, "result": {}})
    elif method == "session/cancel":
        cancelled.add(params.get("sessionId"))
    elif method == "session/prompt":
        threading.Thread(target=handle_prompt, args=(rid, params), daemon=True).start()
'''


class AgyAcpClientTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.server_script = self.root / "fake_acp_server.py"
        self.server_script.write_text(FAKE_ACP_SERVER_CODE, encoding="utf-8")
        self.worktree = self.root / "worktree"
        self.worktree.mkdir()
        self.outside = self.root / "outside"
        self.outside.mkdir()
        self.momo_cli = self.root / "bin/momo-cli"
        self.momo_cli.parent.mkdir()
        self.momo_cli.write_text("#!/bin/sh\necho ok\n", encoding="utf-8")
        self.momo_cli.chmod(0o700)

    def _make_client(self) -> AgyAcpClient:
        return AgyAcpClient(
            cwd=self.worktree,
            cmd_override=[sys.executable, "-u", str(self.server_script)],
        )

    def test_official_launch_command_always_enforces_sandbox_and_disable_telemetry(self) -> None:
        client = AgyAcpClient(binary="/usr/local/bin/agy", cwd=self.worktree)
        cmd = client._build_command()
        self.assertEqual(cmd[:5], ["/usr/local/bin/agy", "acp", "--stdio", "--disable-telemetry", "--sandbox"])

    def test_lifecycle_system_prompt_model_fallback_malformed_frame_and_cleanup(self) -> None:
        client = self._make_client()
        try:
            init = client.start()
            self.assertEqual(init["agentInfo"]["name"], "Fake ACP")
            sid = client.new_session(
                cwd=self.worktree,
                system_prompt_append="SYS_MARKER",
                model="gemini-4-carbon-low",
            )
            turn = client.prompt(sid, "EMIT_MALFORMED hello world", policy=DenyAllPolicy())
            self.assertEqual(turn.stop_reason, "end_turn")
            self.assertIn("MODEL=gemini-4-carbon-low", turn.text)
            self.assertIn("SYS=SYS_MARKER", turn.text)
            self.assertEqual(turn.usage.get("totalTokens"), 54)

            # Fallback from session/set_model to session/set_config_option (model + thought_level)
            client.set_model(sid, "force-fallback-high")
            turn2 = client.prompt(sid, "check model", policy=DenyAllPolicy())
            self.assertIn("MODEL=force-fallback-high", turn2.text)

            # Resume & fallback to session/load
            resumed = client.resume_session("unknown-session-id", cwd=self.worktree)
            self.assertEqual(resumed["sessionId"], "unknown-session-id")

            proc = client._proc
            client.close_session(sid)
        finally:
            client.close()
        self.assertFalse(client.alive)
        self.assertIsNotNone(proc.poll())

    def test_cancel_timeout_rpc_error_and_unexpected_crash(self) -> None:
        client = self._make_client()
        try:
            client.start()
            sid = client.new_session(cwd=self.worktree)

            # 1. Stop event sends session/cancel and resolves cleanly.
            stop = threading.Event()
            threading.Timer(0.15, stop.set).start()
            cancelled_turn = client.prompt(sid, "HANG_FOREVER", policy=DenyAllPolicy(), timeout=10.0, stop=stop)
            self.assertEqual(cancelled_turn.stop_reason, "cancelled")

            # 2. RPC error surfaces as AcpRpcError with code & message.
            with self.assertRaises(AcpRpcError) as ctx:
                client.prompt(sid, "RPC_ERROR", policy=DenyAllPolicy())
            self.assertEqual(ctx.exception.code, -32000)
            self.assertIn("quota_exceeded", str(ctx.exception))

            # 3. Hard timeout surfaces AcpTimeoutError.
            with self.assertRaises(AcpTimeoutError):
                client.prompt(sid, "HANG_FOREVER", policy=DenyAllPolicy(), timeout=0.2)
            # Clear server-side cancelled flag via a normal turn or new session.
            sid2 = client.new_session(cwd=self.worktree)

            # 4. Unexpected server crash immediately unblocks pending RPC with AcpProcessExitedError.
            with self.assertRaises(AcpProcessExitedError):
                client.prompt(sid2, "CRASH_NOW", policy=DenyAllPolicy(), timeout=5.0)
        finally:
            client.close()

    def test_readonly_policy_blocks_mutations_and_sensitive_paths_end_to_end(self) -> None:
        policy = ReadOnlyPolicy(allowed_read_roots=(self.worktree,), momo_cli_path=self.momo_cli)
        client = self._make_client()
        try:
            client.start()
            sid = client.new_session(cwd=self.worktree)

            cases = [
                # Allowed read inside worktree
                ({"name": "read_file", "kind": "read", "args": {"Path": str(self.worktree / "note.md")}}, "ALLOW"),
                # Allowed read-only momo-cli
                ({"name": "run_command", "kind": "execute", "args": {"CommandLine": f"{self.momo_cli} situation"}}, "ALLOW"),
                ({"name": "run_command", "kind": "execute", "args": {"CommandLine": f"{self.momo_cli} notebook read --path projects/x.md"}}, "ALLOW"),
                # Denied write_file
                ({"name": "write_file", "kind": "edit", "args": {"Path": str(self.worktree / "out.txt")}}, "DENY"),
                # Denied mutating momo-cli
                ({"name": "run_command", "kind": "execute", "args": {"CommandLine": f"{self.momo_cli} notebook write --path x.md"}}, "DENY"),
                ({"name": "run_command", "kind": "execute", "args": {"CommandLine": f"{self.momo_cli} today-todos add --title foo"}}, "DENY"),
                # Denied shell chaining on momo-cli
                ({"name": "run_command", "kind": "execute", "args": {"CommandLine": f"{self.momo_cli} situation; rm -rf /tmp/x"}}, "DENY"),
                # Denied sensitive credential read
                ({"name": "read_file", "kind": "read", "args": {"Path": str(self.worktree / ".env")}}, "DENY"),
                # Denied read outside allowed_read_roots
                ({"name": "read_file", "kind": "read", "args": {"Path": str(self.outside / "secret.txt")}}, "DENY"),
                # Denied arbitrary shell
                ({"name": "run_command", "kind": "execute", "args": {"CommandLine": "echo hi > out.txt"}}, "DENY"),
            ]
            for spec, expected in cases:
                with self.subTest(spec=spec):
                    turn = client.prompt(sid, "ASK_PERM:" + json.dumps(spec), policy=policy)
                    self.assertEqual(turn.text, f"PERM_RESULT={expected}")
        finally:
            client.close()

    def test_scoped_worktree_policy_confines_writes_and_escalates_external_actions(self) -> None:
        # Create a symlink inside worktree pointing outside to test realpath escape defense!
        escape_link = self.worktree / "escape_link"
        escape_link.symlink_to(self.outside)

        policy = ScopedWorktreePolicy(self.worktree, momo_cli_path=self.momo_cli)
        client = self._make_client()
        try:
            client.start()
            sid = client.new_session(cwd=self.worktree)

            # 1. Write inside worktree -> ALLOW
            t_ok = client.prompt(
                sid,
                "ASK_PERM:" + json.dumps({"name": "write_file", "kind": "edit", "args": {"Path": str(self.worktree / "demo.html")}}),
                policy=policy,
            )
            self.assertEqual(t_ok.text, "PERM_RESULT=ALLOW")
            self.assertEqual(t_ok.escalations, [])

            # 2. Write outside worktree -> DENY + escalation
            t_out = client.prompt(
                sid,
                "ASK_PERM:" + json.dumps({"name": "write_file", "kind": "edit", "args": {"Path": str(self.outside / "pwn.txt")}}),
                policy=policy,
            )
            self.assertEqual(t_out.text, "PERM_RESULT=DENY")
            self.assertEqual(len(t_out.escalations), 1)
            card = format_escalations_as_momo_choices(t_out.escalations)
            self.assertIn("```momo-choices", card)
            self.assertIn("pwn.txt", card)

            # 3. Symlink escape -> DENY + escalation
            t_sym = client.prompt(
                sid,
                "ASK_PERM:" + json.dumps({"name": "write_file", "kind": "edit", "args": {"Path": str(escape_link / "pwn2.txt")}}),
                policy=policy,
            )
            self.assertEqual(t_sym.text, "PERM_RESULT=DENY")
            self.assertEqual(len(t_sym.escalations), 1)

            # 4. External side-effect command (`git push`) -> DENY + escalation
            t_push = client.prompt(
                sid,
                "ASK_PERM:" + json.dumps({"name": "run_command", "kind": "execute", "args": {"CommandLine": "git push origin main"}}),
                policy=policy,
            )
            self.assertEqual(t_push.text, "PERM_RESULT=DENY")
            self.assertEqual(len(t_push.escalations), 1)

            # 5. Safe worktree command (`git status`) & local momo-cli write -> ALLOW
            t_git = client.prompt(
                sid,
                "ASK_PERM:" + json.dumps({"name": "run_command", "kind": "execute", "args": {"CommandLine": "git status"}}),
                policy=policy,
            )
            self.assertEqual(t_git.text, "PERM_RESULT=ALLOW")
            t_cli = client.prompt(
                sid,
                "ASK_PERM:" + json.dumps({"name": "run_command", "kind": "execute", "args": {"CommandLine": f"{self.momo_cli} today-todos add --title 测试"}}),
                policy=policy,
            )
            self.assertEqual(t_cli.text, "PERM_RESULT=ALLOW")
        finally:
            client.close()


if __name__ == "__main__":
    unittest.main()

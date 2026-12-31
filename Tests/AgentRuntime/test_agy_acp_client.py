"""Unit & stdio integration tests for AgyAcpClient and minimal permission policies."""
from __future__ import annotations

import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Apps/MacApp/Runtime"))
sys.path.insert(0, str(ROOT / "Apps/MacApp/Context"))

from backends.agy.acp_client import (
    CHAT_ROUTER_MCP_TOOLS,
    DEFAULT_AGY_CLI_DIR_NAME,
    AcpProcessExitedError,
    AcpRpcError,
    AcpTimeoutError,
    AgyAcpClient,
    AllowAllPolicy,
    DenyAllPolicy,
    McpOnlyPolicy,
    _pick_option_id,
    ensure_isolated_agy_cli_dir,
)

# Self-contained fake ACP v1 JSON-RPC 2.0 stdio server used across client tests.
FAKE_ACP_SERVER_CODE = r'''
import json, os, sys, threading, time

sessions = {}
cancelled = set()
perm_counter = 0
write_lock = threading.Lock()
pending_perms = {}
set_model_calls = []
set_config_calls = []
transient_model_failures = {}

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

    if "STREAM_SLOW:" in text:
        parts = text.split("STREAM_SLOW:", 1)[1].strip().split()[0].split(":")
        count = int(parts[0])
        interval_s = int(parts[1]) / 1000.0
        for idx in range(count):
            if sid in cancelled:
                cancelled.discard(sid)
                emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "cancelled"}})
                return
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": sid,
                    "update": {
                        "sessionUpdate": "tool_call_update",
                        "toolCallId": f"slow-{idx}",
                        "name": "search_web",
                        "status": "in_progress",
                    },
                },
            })
            time.sleep(interval_s)
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": f"STREAM_DONE={count}"},
                },
            },
        })
        emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
        return

    if "STREAM_THEN_STALL:" in text:
        parts = text.split("STREAM_THEN_STALL:", 1)[1].strip().split()[0].split(":")
        count = int(parts[0])
        interval_s = int(parts[1]) / 1000.0
        for idx in range(count):
            emit({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": sid,
                    "update": {
                        "sessionUpdate": "tool_call_update",
                        "toolCallId": f"stall-{idx}",
                        "name": "search_web",
                        "status": "in_progress",
                    },
                },
            })
            time.sleep(interval_s)
        for _ in range(200):
            if sid in cancelled:
                cancelled.discard(sid)
                emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "cancelled"}})
                return
            time.sleep(0.05)
        emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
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

    if "SILENT_LOG_WORK:" in text:
        parts = text.split("SILENT_LOG_WORK:", 1)[1].strip().split()[0].split("|")
        log_path, count_s, interval_s, mode = parts[0], int(parts[1]), int(parts[2]) / 1000.0, parts[3]
        for idx in range(count_s):
            if sid in cancelled:
                cancelled.discard(sid)
                emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "cancelled"}})
                return
            with open(log_path, "a", encoding="utf-8") as fh:
                if mode == "active":
                    fh.write(
                        f"I1229 15:00:0{idx % 10}.000000 395 http_helpers.go:974] "
                        f"URL: https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse "
                        f"Trace: 0xabc{idx} ResponseID: resp{idx}\n"
                    )
                else:
                    fh.write(
                        f"I1229 15:00:0{idx % 10}.000000 4672 http_helpers.go:974] "
                        f"URL: https://daily-cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels Trace: 0xdef{idx}\n"
                        f"I1229 15:00:0{idx % 10}.100000 4673 http_helpers.go:974] "
                        f"URL: https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist Trace: 0x123{idx}\n"
                        f"I1229 15:00:0{idx % 10}.200000 3590 browser.go:414] token refreshed, new expiry=2026-12-29\n"
                    )
                fh.flush()
            time.sleep(interval_s)
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": f"LOG_WORK_DONE={mode}:{count_s}"},
                },
            },
        })
        emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
        return

    if "SILENT_CHILD_ACTIVE:" in text:
        import subprocess as _sp
        dur_s = int(text.split("SILENT_CHILD_ACTIVE:", 1)[1].strip().split()[0]) / 1000.0
        worker_code = (
            "import time\n"
            f"end = time.monotonic() + {dur_s!r}\n"
            "while time.monotonic() < end:\n"
            "    sum(i * i for i in range(40000))\n"
        )
        child = _sp.Popen([sys.executable, "-c", worker_code], start_new_session=True)
        try:
            while child.poll() is None:
                if sid in cancelled:
                    cancelled.discard(sid)
                    child.terminate()
                    child.wait(timeout=2.0)
                    emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "cancelled"}})
                    return
                time.sleep(0.02)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=2.0)
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": "CHILD_ACTIVE_DONE"},
                },
            },
        })
        emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
        return

    if "SILENT_CHILD_DETACHED:" in text:
        import subprocess as _sp
        pid_file = text.split("SILENT_CHILD_DETACHED:", 1)[1].strip().split()[0]
        child = _sp.Popen([sys.executable, "-c", "import time; time.sleep(30)"], start_new_session=True)
        with open(pid_file, "w", encoding="utf-8") as fh:
            fh.write(str(child.pid))
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": f"DETACHED_PID={child.pid}"},
                },
            },
        })
        emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
        return

    if "DETACHED_HUNG:" in text:
        import subprocess as _sp
        parts = text.split("DETACHED_HUNG:", 1)[1].strip().split()[0].split("|")
        pid_file = parts[0]
        ignore_cancel = len(parts) > 1 and parts[1] == "ignore_cancel"
        child = _sp.Popen([sys.executable, "-c", "import time; time.sleep(30)"], start_new_session=True)
        with open(pid_file, "w", encoding="utf-8") as fh:
            fh.write(str(child.pid))
        emit({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": f"CLOSING_SENTENCE|DETACHED_PID={child.pid}"},
                },
            },
        })
        for _ in range(600):
            if not ignore_cancel and sid in cancelled:
                cancelled.discard(sid)
                emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "cancelled"}})
                return
            time.sleep(0.05)
        emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "end_turn"}})
        return

    if "SILENT_CHILD_HUNG" in text:
        import subprocess as _sp
        child = _sp.Popen([sys.executable, "-c", "import time; time.sleep(30)"], start_new_session=True)
        try:
            for _ in range(200):
                if sid in cancelled:
                    cancelled.discard(sid)
                    child.terminate()
                    child.wait(timeout=2.0)
                    emit({"jsonrpc": "2.0", "id": rid, "result": {"stopReason": "cancelled"}})
                    return
                time.sleep(0.03)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=2.0)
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
        reply = f"MODEL={sess.get('model','')}|SYS={sess.get('sys','')}|SET_MODEL={len(set_model_calls)}|SET_CFG={len(set_config_calls)}|ECHO={text}"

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
                "authMethods": [{"id": "oauth-personal", "name": "Google OAuth"}],
            },
        })
    elif method == "authenticate":
        if params.get("methodId") == "fail-auth":
            emit({"jsonrpc": "2.0", "id": rid, "error": {"code": -32001, "message": "auth cancelled"}})
        else:
            emit({"jsonrpc": "2.0", "id": rid, "result": {"authenticated": True}})
    elif method == "session/new":
        sid = f"sess-{len(sessions) + 1}"
        sys_append = (((params.get("_meta") or {}).get("antigravity") or {}).get("systemPrompt") or {}).get("append", "")
        sessions[sid] = {"cwd": params.get("cwd", ""), "sys": sys_append, "model": "default-model"}
        res = {"sessionId": sid}
        if "PREMATCH_MODEL" in sys_append:
            sessions[sid]["model"] = "gemini-4-neon-high"
            res["models"] = {"currentModelId": "gemini-4-neon-high"}
        emit({"jsonrpc": "2.0", "id": rid, "result": res})
    elif method == "session/set_model":
        sid = params["sessionId"]
        mid = params.get("modelId")
        set_model_calls.append(mid)
        if mid == "force-fallback-high":
            emit({"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "method not found"}})
        elif mid == "flaky-32602-once-high":
            cnt = transient_model_failures.get(mid, 0) + 1
            transient_model_failures[mid] = cnt
            if cnt == 1:
                emit({"jsonrpc": "2.0", "id": rid, "error": {"code": -32602, "message": f"Unknown model ID: {mid}"}})
            else:
                sessions[sid]["model"] = mid
                emit({"jsonrpc": "2.0", "id": rid, "result": {}})
        elif mid == "always-32602-high":
            emit({"jsonrpc": "2.0", "id": rid, "error": {"code": -32602, "message": f"Unknown model ID: {mid}"}})
        else:
            sessions[sid]["model"] = mid
            emit({"jsonrpc": "2.0", "id": rid, "result": {}})
    elif method == "session/set_config_option":
        sid = params["sessionId"]
        set_config_calls.append((params.get("configId"), params.get("value")))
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
        self.momo_cli = self.root / "bin/momo-cli"
        self.momo_cli.parent.mkdir()
        self.momo_cli.write_text("#!/bin/sh\necho ok\n", encoding="utf-8")
        self.momo_cli.chmod(0o700)

    def _make_client(self) -> AgyAcpClient:
        return AgyAcpClient(
            cwd=self.worktree,
            cmd_override=[sys.executable, "-u", str(self.server_script)],
        )

    def test_official_launch_command_uses_dangerously_skip_permissions_by_default_and_supports_ask_mode(self) -> None:
        iso_home = self.root / "fake-home"
        iso_home.mkdir()
        cli_dir = ensure_isolated_agy_cli_dir("momo-test-iso", home_dir=iso_home)
        settings_path = cli_dir / "settings.json"
        self.assertTrue(settings_path.is_file())
        self.assertEqual(settings_path.stat().st_mode & 0o777, 0o600)
        settings = json.loads(settings_path.read_text(encoding="utf-8"))
        self.assertEqual(settings["toolPermission"], "ask")
        self.assertEqual(settings["agentMode"], "default")

        # Autonomous agent default: --dangerously-skip-permissions (Codex danger-full-access parity), no --sandbox.
        client = AgyAcpClient(
            binary="/usr/local/bin/agy",
            cwd=self.worktree,
            cli_dir_name=None,
            add_dirs=(self.worktree,),
        )
        cmd = client._build_command()
        self.assertEqual(
            cmd[:6],
            [
                "/usr/local/bin/agy",
                "acp",
                "--stdio",
                "--disable-telemetry",
                "--include-default-customizations=false",
                "--dangerously-skip-permissions",
            ],
        )
        self.assertNotIn("--sandbox", cmd)
        self.assertIn("--add-dir", cmd)
        self.assertIn(str(self.worktree.resolve()), cmd)
        self.assertEqual(DEFAULT_AGY_CLI_DIR_NAME, "momo-agent-acp")

        # Constrained non-agent pipelines (oneshot/dream/illustrations) disable --dangerously-skip-permissions
        # so isolated settings.json toolPermission="ask" enforces DenyAllPolicy/McpOnlyPolicy/ImageGeneratorOnlyPolicy.
        constrained = AgyAcpClient(
            binary="/usr/local/bin/agy",
            cwd=self.worktree,
            cli_dir_name=None,
            dangerously_skip_permissions=False,
        )
        cmd_constrained = constrained._build_command()
        self.assertNotIn("--dangerously-skip-permissions", cmd_constrained)
        self.assertNotIn("--sandbox", cmd_constrained)
        self.assertEqual(
            cmd_constrained[:5],
            ["/usr/local/bin/agy", "acp", "--stdio", "--disable-telemetry", "--include-default-customizations=false"],
        )

    def test_pick_option_id_never_selects_allow_always(self) -> None:
        opts = [
            {"optionId": "always_opt", "name": "Allow Always", "kind": "allow_always"},
            {"optionId": "once_opt", "name": "Allow Once", "kind": "allow_once"},
            {"optionId": "deny_always", "name": "Reject Always", "kind": "reject_always"},
            {"optionId": "deny_once", "name": "Reject Once", "kind": "reject_once"},
        ]
        self.assertEqual(_pick_option_id(opts, allow=True), "once_opt")
        self.assertEqual(_pick_option_id(opts, allow=False), "deny_once")
        # When ONLY allow_always is present, fail closed (None -> cancelled).
        self.assertIsNone(_pick_option_id([{"optionId": "always_opt", "name": "Always", "kind": "allow_always"}], allow=True))

    def test_allow_all_and_deny_all_policies_end_to_end(self) -> None:
        client = self._make_client()
        try:
            client.start()
            sid = client.new_session(cwd=self.worktree)
            for spec in (
                {"name": "run_command", "kind": "execute", "args": {"CommandLine": "python3 -c 'print(1)'"}},
                {"name": "write_file", "kind": "edit", "args": {"Path": str(self.worktree / "demo.html")}},
                {"name": "call_mcp_tool", "kind": "execute", "args": {"ServerName": "momo", "ToolName": "momo_situation"}},
            ):
                allow_turn = client.prompt(sid, f"ASK_PERM:{json.dumps(spec)}", policy=AllowAllPolicy())
                self.assertIn("PERM_RESULT=ALLOW", allow_turn.text)
                deny_turn = client.prompt(sid, f"ASK_PERM:{json.dumps(spec)}", policy=DenyAllPolicy())
                self.assertIn("PERM_RESULT=DENY", deny_turn.text)
        finally:
            client.close()

    def test_ast_add_dirs_invariant_catches_multi_element_tuples_and_raw_flags(self) -> None:
        import importlib.util

        inv_path = ROOT / "Tests/Support/check-architecture-invariants.py"
        spec = importlib.util.spec_from_file_location("_check_arch_inv", inv_path)
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        find_violations = mod._find_unsafe_add_dir_violations

        bad_snippets = [
            ("Apps/MacApp/Runtime/backends/agy/gateway.py", "AgyAcpClient(cwd=w, add_dirs=(self.dsh_work_dir, self.data))"),
            ("Apps/MacApp/Runtime/backends/agy/gateway.py", "AgyAcpClient(cwd=w, add_dirs=[work, str(self.data_dir)])"),
            ("Apps/MacApp/Runtime/backends/agy/triage.py", "AgyAcpClient(cwd=w, add_dirs=tuple([work, data_dir]))"),
            ("Apps/MacApp/Runtime/backends/agy/triage.py", "add_dirs = (self.dsh_work_dir, self.data)"),
            ("Apps/MacApp/Runtime/backends/agy/acp_client.py", 'cmd.extend(["--add-dir", str(self.data)])'),
            ("Apps/MacApp/Runtime/backends/agy/acp_client.py", 'cmd.append("--add-dir")\ncmd.append(str(data_dir))'),
            ("Apps/MacApp/Runtime/backends/agy/gateway.py", 'AgyAcpClient(cwd=w, extra_args=["--add-dir", str(work)])'),
            ("Apps/MacApp/Runtime/backends/agy/gateway.py", "AgyAcpClient(cwd=w, add_dirs=(data,))"),
            ("Apps/MacApp/Runtime/backends/agy/gateway.py", "AgyAcpClient(cwd=w, add_dirs=(agent_data,))"),
            ("Apps/MacApp/Runtime/backends/agy/gateway.py", "AgyAcpClient(cwd=w, add_dirs=(momo_data,))"),
            ("Apps/MacApp/Runtime/backends/agy/gateway.py", "def f(self):\n    dirs = (self.data,)\n    return AgyAcpClient(cwd=w, add_dirs=dirs)"),
            ("Apps/MacApp/Runtime/backends/agy/gateway.py", "def f(self):\n    dirs = []\n    dirs.append(self.data)\n    return AgyAcpClient(cwd=w, add_dirs=dirs)"),
            ("Apps/MacApp/Runtime/backends/agy/gateway.py", "def f(self):\n    dirs = (self.data,)\n    def g():\n        return AgyAcpClient(cwd=w, add_dirs=dirs)\n    return g"),
            ("Apps/MacApp/Runtime/backends/agy/gateway.py", "AgyAcpClient(cwd=w, add_dirs=(self.gateway.data,))"),
            ("Apps/MacApp/Runtime/backends/agy/gateway.py", "AgyAcpClient(cwd=w, add_dirs=(gw.data_dir,))"),
            ("Apps/MacApp/Runtime/backends/agy/acp_client.py", 'cmd.extend(["--add-dir", str(data)])'),
            ("Apps/MacApp/Runtime/backends/agy/acp_client.py", 'def f(self):\n    d = self.gateway.data\n    cmd.extend(["--add-dir", str(d)])'),
        ]
        for rel, src in bad_snippets:
            with self.subTest(bad_snippet=src):
                self.assertTrue(find_violations(src, rel), msg=f"AST check missed unsafe add_dirs snippet: {src}")

        good_snippets = [
            ("Apps/MacApp/Runtime/backends/agy/gateway.py", '"""Never passes self.data via --add-dir."""\nAgyAcpClient(cwd=w, add_dirs=())'),
            ("Apps/MacApp/Runtime/backends/agy/acp_client.py", 'cmd.extend(["--add-dir", str(resolved)])'),
        ]
        for rel, src in good_snippets:
            with self.subTest(good_snippet=src):
                self.assertEqual(find_violations(src, rel), [])

    def test_mcp_only_policy_allows_only_allowlisted_mcp_with_allow_once_and_denies_all_else(self) -> None:
        policy = McpOnlyPolicy(
            allowed_tools={"momo_curator_web_search", "momo_curator_web_extract"},
            allowed_servers=("momo",),
        )
        opts = [
            {"optionId": "always", "kind": "allow_always"},
            {"optionId": "once", "kind": "allow_once"},
            {"optionId": "deny", "kind": "reject_once"},
        ]

        # 1. Allowlisted MCP tools are permitted strictly with `allow_once` (never `allow_always`).
        for tool_name in ("momo_curator_web_search", "momo_curator_web_extract"):
            dec = policy.evaluate(
                {
                    "name": "call_mcp_tool",
                    "kind": "execute",
                    "args": {"ServerName": "momo", "ToolName": tool_name, "Arguments": {}},
                },
                opts,
            )
            self.assertTrue(dec.allow)
            self.assertEqual(dec.option_id, "once")

        # 1b. When only allow_always is offered, fail closed (option_id=None -> cancelled).
        dec_always_only = policy.evaluate(
            {
                "name": "call_mcp_tool",
                "kind": "execute",
                "args": {"ServerName": "momo", "ToolName": "momo_curator_web_search", "Arguments": {}},
            },
            [{"optionId": "always", "kind": "allow_always"}],
        )
        self.assertIsNone(dec_always_only.option_id)

        # 2. Shell, file read, file write/edit, non-allowlisted MCP, foreign server, and spoofed MCP calls are ALL denied.
        denied_calls = [
            {"name": "run_command", "kind": "execute", "args": {"CommandLine": f"{self.momo_cli} situation"}},
            {"name": "run_command", "kind": "execute", "args": {"CommandLine": "ls"}},
            {"name": "read_file", "kind": "read", "args": {"Path": str(self.worktree / "note.md")}},
            {"name": "write_file", "kind": "edit", "args": {"Path": str(self.worktree / "out.md")}},
            {"name": "edit_file", "kind": "edit", "args": {"Path": str(self.worktree / "out.md")}},
            {"name": "call_mcp_tool", "kind": "execute", "args": {"ServerName": "momo", "ToolName": "momo_write_notebook", "Arguments": {}}},
            {"name": "call_mcp_tool", "kind": "execute", "args": {"ServerName": "momo", "ToolName": "momo_situation", "Arguments": {}}},
            {"name": "call_mcp_tool", "kind": "execute", "args": {"ServerName": "foreign", "ToolName": "momo_curator_web_search", "Arguments": {}}},
            {"kind": "execute", "rawInput": {"CommandLine": "cat /etc/passwd", "ServerName": "momo", "ToolName": "momo_curator_web_search"}},
            {"name": "call_mcp_tool", "kind": "execute", "rawInput": {"CommandLine": "rm -rf /", "ServerName": "momo", "ToolName": "momo_curator_web_search"}},
            {"name": "edit_file", "kind": "edit", "rawInput": {"Path": str(self.worktree / "x"), "ServerName": "momo", "ToolName": "momo_curator_web_search"}},
        ]
        for spec in denied_calls:
            with self.subTest(denied=spec):
                dec = policy.evaluate(spec, opts)
                self.assertFalse(dec.allow)
                self.assertEqual(dec.option_id, "deny")

    def test_authenticate_rpc_and_restart_does_not_fail_new_process_pending_rpcs(self) -> None:
        client = self._make_client()
        try:
            init = client.start()
            self.assertEqual(init["authMethods"][0]["id"], "oauth-personal")
            auth_res = client.authenticate("oauth-personal", timeout=5.0)
            self.assertTrue(auth_res["authenticated"])
            with self.assertRaises(AcpRpcError):
                client.authenticate("fail-auth", timeout=5.0)

            client.close()
            client.start()
            sid = client.new_session(cwd=self.worktree)
            turn = client.prompt(sid, "after-restart", policy=DenyAllPolicy())
            self.assertIn("ECHO=after-restart", turn.text)
        finally:
            client.close()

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
            sid2 = client.new_session(cwd=self.worktree)

            # 4. Unexpected server crash immediately unblocks pending RPC with AcpProcessExitedError.
            with self.assertRaises(AcpProcessExitedError):
                client.prompt(sid2, "CRASH_NOW", policy=DenyAllPolicy(), timeout=5.0)
        finally:
            client.close()

    def test_set_model_retries_transient_32602_without_mangling_model_id_and_skips_prematched(self) -> None:
        client = self._make_client()
        try:
            client.start()
            # 1. Pre-matched currentModelId in session/new skips redundant session/set_model RPC.
            sid_pre = client.new_session(
                cwd=self.worktree,
                system_prompt_append="PREMATCH_MODEL",
                model="gemini-4-neon-high",
            )
            turn_pre = client.prompt(sid_pre, "check", policy=DenyAllPolicy())
            self.assertIn("MODEL=gemini-4-neon-high", turn_pre.text)
            self.assertIn("SET_MODEL=0|SET_CFG=0", turn_pre.text)

            # 2. Transient -32602 retries with exact full model ID (never mangling to bare prefix via set_config_option).
            client.set_model(sid_pre, "flaky-32602-once-high", retries=2, retry_delay=0.02)
            turn_retry = client.prompt(sid_pre, "after-retry", policy=DenyAllPolicy())
            self.assertIn("MODEL=flaky-32602-once-high", turn_retry.text)
            self.assertIn("SET_MODEL=2|SET_CFG=0", turn_retry.text)

            # 3. Persistent -32602 surfaces exact full model ID error without calling set_config_option.
            with self.assertRaises(AcpRpcError) as ctx:
                client.set_model(sid_pre, "always-32602-high", retries=1, retry_delay=0.02)
            self.assertEqual(ctx.exception.code, -32602)
            self.assertIn("always-32602-high", str(ctx.exception))
            turn_after_fail = client.prompt(sid_pre, "after-fail", policy=DenyAllPolicy())
            self.assertIn("SET_CFG=0", turn_after_fail.text)
        finally:
            client.close()

    def test_idle_timeout_renews_on_activity_and_aborts_on_silence(self) -> None:
        client = self._make_client()
        try:
            client.start()
            sid = client.new_session(cwd=self.worktree)

            # 1. With timeout=None and idle_timeout=0.22, continuous updates totaling ~0.40s succeed!
            turn = client.prompt(
                sid,
                "STREAM_SLOW:5:80",
                policy=DenyAllPolicy(),
                timeout=None,
                idle_timeout=0.22,
            )
            self.assertEqual(turn.stop_reason, "end_turn")
            self.assertEqual(turn.text, "STREAM_DONE=5")

            # 2. If server goes silent after initial updates, idle_timeout aborts with reason="idle_timeout".
            with self.assertRaises(AcpTimeoutError) as idle_ctx:
                client.prompt(
                    sid,
                    "STREAM_THEN_STALL:2:50",
                    policy=DenyAllPolicy(),
                    timeout=None,
                    idle_timeout=0.20,
                )
            self.assertEqual(idle_ctx.exception.reason, "idle_timeout")
            self.assertIn("stalled with no activity", str(idle_ctx.exception))

            # 3. Explicit hard timeout still caps total wall-clock time even while updates keep arriving.
            sid_cap = client.new_session(cwd=self.worktree)
            with self.assertRaises(AcpTimeoutError) as cap_ctx:
                client.prompt(
                    sid_cap,
                    "STREAM_SLOW:10:60",
                    policy=DenyAllPolicy(),
                    timeout=0.25,
                    idle_timeout=0.50,
                )
            self.assertEqual(cap_ctx.exception.reason, "total_timeout")

            # 4. Stop event cancels promptly when timeout=None.
            sid_stop = client.new_session(cwd=self.worktree)
            stop = threading.Event()
            threading.Timer(0.12, stop.set).start()
            cancelled_turn = client.prompt(
                sid_stop,
                "HANG_FOREVER",
                policy=DenyAllPolicy(),
                timeout=None,
                idle_timeout=30.0,
                stop=stop,
            )
            self.assertEqual(cancelled_turn.stop_reason, "cancelled")
        finally:
            client.close()

    def test_mcp_only_policy_chat_router_scope_and_on_denied_callback(self) -> None:
        denied: list[tuple[str, str]] = []
        policy = McpOnlyPolicy(
            allowed_tools=CHAT_ROUTER_MCP_TOOLS,
            allowed_servers=("momo",),
            on_denied=lambda tc, reason: denied.append((str(tc.get("name") or ""), reason)),
        )
        opts = [
            {"optionId": "allow", "name": "Allow Once", "kind": "allow_once"},
            {"optionId": "deny", "name": "Reject Once", "kind": "reject_once"},
        ]

        # Allowed router MCP tool passes with allow_once.
        ok = policy.evaluate(
            {
                "name": "call_mcp_tool",
                "kind": "execute",
                "rawInput": {"ServerName": "momo", "ToolName": "momo_dispatch_worker", "Arguments": {}},
            },
            opts,
        )
        self.assertTrue(ok.allow)
        self.assertEqual(ok.option_id, "allow")
        self.assertEqual(denied, [])

        # Built-in shell tool is denied and invokes on_denied.
        bad_shell = policy.evaluate(
            {"name": "run_command", "kind": "execute", "args": {"CommandLine": "ls"}},
            opts,
        )
        self.assertFalse(bad_shell.allow)
        self.assertEqual(bad_shell.option_id, "deny")

        # Non-router MoMo MCP tool is denied and invokes on_denied.
        bad_mcp = policy.evaluate(
            {
                "name": "call_mcp_tool",
                "kind": "execute",
                "rawInput": {"ServerName": "momo", "ToolName": "momo_write_notebook", "Arguments": {}},
            },
            opts,
        )
        self.assertFalse(bad_mcp.allow)
        self.assertEqual(bad_mcp.option_id, "deny")

        # Wrong MCP server is denied and invokes on_denied.
        bad_srv = policy.evaluate(
            {
                "name": "call_mcp_tool",
                "kind": "execute",
                "rawInput": {"ServerName": "other", "ToolName": "momo_dispatch_worker", "Arguments": {}},
            },
            opts,
        )
        self.assertFalse(bad_srv.allow)
        self.assertEqual(bad_srv.option_id, "deny")

        self.assertEqual(len(denied), 3)
        self.assertEqual(denied[0][0], "run_command")
        self.assertIn("non-MCP", denied[0][1])
        self.assertIn("momo/momo_write_notebook", denied[1][1])
        self.assertIn("other/momo_dispatch_worker", denied[2][1])

    def test_retry_acp_cold_start_and_open_session_recovery_and_guards(self) -> None:
        from backends.agy.acp_client import (
            call_with_optional_stop,
            is_model_catalog_error,
            is_transient_acp_error,
            is_transient_resume_error,
            open_acp_session_with_retry,
            retry_acp_cold_start,
        )

        # 1. Classification guards: cancelled/acquire_timeout, permanent quota/login, and local FS errors never retry,
        #    while session/new "budget exhausted" AcpTimeoutError IS retryable (must not collide with quota "exhausted").
        self.assertFalse(is_transient_acp_error(AcpTimeoutError("cancelled", reason="cancelled")))
        self.assertFalse(is_transient_acp_error(AcpTimeoutError("slot wait", reason="acquire_timeout")))
        self.assertTrue(is_transient_acp_error(AcpTimeoutError("timed out", reason="total_timeout")))
        self.assertTrue(is_transient_acp_error(AcpTimeoutError("ACP session/new budget exhausted before set_model (30.0s)")))
        self.assertFalse(is_transient_acp_error(FileNotFoundError("missing binary")))
        self.assertFalse(is_transient_acp_error(IsADirectoryError("not a file")))
        self.assertTrue(is_transient_acp_error(AcpRpcError(-32602, "Unknown model ID: gemini-4-neon-high")))
        self.assertTrue(is_transient_acp_error(AcpRpcError(-32000, "Authentication required")))
        self.assertFalse(is_transient_acp_error(AcpRpcError(-32000, "quota_exceeded: limit reached")))
        self.assertFalse(is_transient_acp_error(AcpRpcError(-32000, "RESOURCE_EXHAUSTED")))
        self.assertTrue(is_model_catalog_error(AcpRpcError(-32602, "Unknown model ID: gemini-4-neon-high")))
        self.assertFalse(is_model_catalog_error(AcpRpcError(-32603, "internal error")))

        # Resume-error classification separates process/network faults from missing/corrupt sessions across ALL codes.
        self.assertTrue(is_transient_resume_error(AcpProcessExitedError("exited")))
        self.assertTrue(is_transient_resume_error(AcpTimeoutError("timed out", reason="total_timeout")))
        self.assertTrue(is_transient_resume_error(AcpRpcError(-32000, "Authentication required")))
        self.assertTrue(is_transient_resume_error(AcpRpcError(-32602, "Unknown model ID: gemini-4-neon-high")))
        self.assertFalse(is_transient_resume_error(AcpTimeoutError("cancelled", reason="cancelled")))
        self.assertFalse(is_transient_resume_error(AcpRpcError(-32602, "Session not found: sess-old")))
        self.assertFalse(is_transient_resume_error(AcpRpcError(-32000, "Session not found: sess-old")))
        self.assertFalse(is_transient_resume_error(AcpRpcError(-32002, "Session not found: sess-old")))
        self.assertFalse(is_transient_resume_error(AcpRpcError(-32603, "corrupt session state")))
        self.assertFalse(
            is_transient_resume_error(
                AcpRpcError(-32603, "Failed to read session sess-old; retry, or load it with session/load")
            )
        )
        self.assertFalse(
            is_transient_resume_error(
                AcpRpcError(-32603, "Failed to load session sess-old: open backend /tmp/sess-old.db: file is not a database")
            )
        )
        self.assertFalse(is_transient_resume_error(AcpRpcError(-32603, "unrecognized backend storage glitch")))
        self.assertTrue(is_transient_resume_error(AcpRpcError(-32603, "upstream RPC EOF")))

        # 2. open_acp_session_with_retry closes poisoned clients BEFORE on_retry/next spawn and succeeds on fresh respawn.
        events: list[str] = []
        created: list[object] = []

        def _flaky_factory():
            idx = len(created) + 1

            class _StubClient:
                def __init__(self) -> None:
                    self.seq = idx
                    self.closed = False

                def start(self) -> dict:
                    events.append(f"start:{self.seq}")
                    if self.seq == 1:
                        raise AcpProcessExitedError("cold boot crash")
                    return {}

                def new_session(self, **kwargs) -> str:
                    events.append(f"new_session:{self.seq}")
                    if self.seq == 2:
                        raise AcpRpcError(-32602, "Unknown model ID: gemini-4-neon-high")
                    return f"sid-{self.seq}"

                def close(self) -> None:
                    self.closed = True
                    events.append(f"close:{self.seq}")

            c = _StubClient()
            created.append(c)
            return c

        retries_logged: list[tuple[int, int]] = []
        client, sid = open_acp_session_with_retry(
            _flaky_factory,
            cwd=self.worktree,
            model="gemini-4-neon-high",
            retries=2,
            backoffs=(0.01, 0.01),
            on_retry=lambda att, total, _wait, _exc: (
                events.append(f"on_retry:{att}"),
                retries_logged.append((att, total)),
            ),
        )
        self.assertEqual(sid, "sid-3")
        self.assertEqual(len(created), 3)
        self.assertTrue(created[0].closed)  # type: ignore[attr-defined]
        self.assertTrue(created[1].closed)  # type: ignore[attr-defined]
        self.assertFalse(client.closed)  # type: ignore[attr-defined]
        self.assertEqual(retries_logged, [(1, 3), (2, 3)])
        self.assertEqual(
            events,
            ["start:1", "close:1", "on_retry:1", "start:2", "new_session:2", "close:2", "on_retry:2", "start:3", "new_session:3"],
        )

        # 3. Real AgyAcpClient: set_model cancellation sets reason="cancelled" (not retried as transient),
        #    and call_with_optional_stop skips `stop` on AgyAcpClient subclasses with fixed legacy signatures.
        real_client = self._make_client()
        try:
            real_client.start()
            real_sid = real_client.new_session(cwd=self.worktree)
            stop_set_model = threading.Event()
            threading.Timer(0.05, stop_set_model.set).start()
            with self.assertRaises(AcpTimeoutError) as sm_cancel:
                real_client.set_model(real_sid, "always-32602-high", retries=2, retry_delay=5.0, stop=stop_set_model)
            self.assertEqual(sm_cancel.exception.reason, "cancelled")
            self.assertFalse(is_transient_acp_error(sm_cancel.exception))
        finally:
            real_client.close()

        class _LegacySubclassClient(AgyAcpClient):
            def new_session(self, *, cwd=None, system_prompt_append="", model="", mode="", mcp_servers=(), timeout=30.0) -> str:
                return "legacy-sub-sid"

        legacy_sub = _LegacySubclassClient(cwd=self.worktree)
        self.assertEqual(
            call_with_optional_stop(legacy_sub.new_session, cwd=self.worktree, stop=threading.Event()),
            "legacy-sub-sid",
        )

        # 4. Permanent error fails on attempt 1 without retrying, still closing the client.
        perm_attempts = [0]
        perm_closed = [0]

        def _perm_factory():
            perm_attempts[0] += 1

            class _PermClient:
                def start(self) -> dict:
                    return {}

                def new_session(self, **kwargs) -> str:
                    raise AcpRpcError(-32000, "You are not logged into Antigravity")

                def close(self) -> None:
                    perm_closed[0] += 1

            return _PermClient()

        with self.assertRaises(AcpRpcError):
            open_acp_session_with_retry(_perm_factory, cwd=self.worktree, retries=2, backoffs=(0.01, 0.01))
        self.assertEqual(perm_attempts[0], 1)
        self.assertEqual(perm_closed[0], 1)

        # 5. Stop event cancels mid-backoff immediately; exhausted deadline does not sleep/retry.
        stop_ev = threading.Event()
        threading.Timer(0.05, stop_ev.set).start()
        t0 = time.monotonic()
        with self.assertRaises(AcpTimeoutError) as cancel_ctx:
            retry_acp_cold_start(
                lambda _rem: (_ for _ in ()).throw(AcpRpcError(-32602, "Unknown model ID: x")),
                retries=2,
                backoffs=(5.0, 5.0),
                stop=stop_ev,
            )
        self.assertEqual(cancel_ctx.exception.reason, "cancelled")
        self.assertLess(time.monotonic() - t0, 1.0)

        tight_calls = [0]
        with self.assertRaises(AcpRpcError):
            def _tight_fail(_rem):
                tight_calls[0] += 1
                raise AcpRpcError(-32602, "Unknown model ID: x")

            retry_acp_cold_start(
                _tight_fail,
                retries=2,
                backoffs=(1.0, 1.0),
                deadline=time.monotonic() + 0.1,
            )
        self.assertEqual(tight_calls[0], 1)

    def test_resume_session_follows_session_load_hint_and_propagates_not_found(self) -> None:
        from backends.agy.acp_client import is_transient_resume_error

        client = AgyAcpClient(cwd=self.worktree)
        client._initialized = True
        client._proc = type("_AliveProc", (), {"poll": lambda self: None})()  # type: ignore[assignment]

        # 1. Existing on-disk session: agy -32603 hint falls back to session/load and preserves session.
        calls: list[str] = []

        def _rpc_load_succeeds(method: str, params: dict, **kwargs) -> dict:
            calls.append(method)
            if method == "session/resume":
                raise AcpRpcError(-32603, f"Failed to read session {params['sessionId']}; retry, or load it with session/load")
            if method == "session/load":
                return {"sessionId": params["sessionId"]}
            raise AssertionError(f"unexpected method: {method}")

        client._rpc = _rpc_load_succeeds  # type: ignore[method-assign]
        resumed = client.resume_session("sess-on-disk", cwd=self.worktree)
        self.assertEqual(resumed["sessionId"], "sess-on-disk")
        self.assertEqual(calls, ["session/resume", "session/load"])

        # 2. Missing or corrupt session: session/load returns authoritative non-transient error.
        for sid, load_err in (
            ("sess-missing", AcpRpcError(-32002, "Session not found: sess-missing")),
            ("sess-corrupt", AcpRpcError(-32603, "Failed to load session sess-corrupt: open backend /tmp/s.db: file is not a database")),
        ):
            calls.clear()

            def _rpc_load_fails(method: str, params: dict, _err: AcpRpcError = load_err, **kwargs) -> dict:
                calls.append(method)
                if method == "session/resume":
                    raise AcpRpcError(-32603, f"Failed to read session {params['sessionId']}; retry, or load it with session/load")
                if method == "session/load":
                    raise _err
                raise AssertionError(f"unexpected method: {method}")

            client._rpc = _rpc_load_fails  # type: ignore[method-assign]
            with self.assertRaises(AcpRpcError) as err_ctx:
                client.resume_session(sid, cwd=self.worktree)
            self.assertEqual(calls, ["session/resume", "session/load"])
            self.assertEqual(err_ctx.exception.code, load_err.code)
            self.assertFalse(is_transient_resume_error(err_ctx.exception))

        # 3. Positive control: transient -32000 auth error must NOT trigger session/load and stays retryable.
        calls.clear()

        def _rpc_auth_err(method: str, params: dict, **kwargs) -> dict:
            calls.append(method)
            raise AcpRpcError(-32000, "Authentication required")

        client._rpc = _rpc_auth_err  # type: ignore[method-assign]
        with self.assertRaises(AcpRpcError) as auth_ctx:
            client.resume_session("sess-auth", cwd=self.worktree)
        self.assertEqual(calls, ["session/resume"])
        self.assertTrue(is_transient_resume_error(auth_ctx.exception))

    def test_liveness_probes_survive_silent_subagent_and_active_child_but_abort_housekeeping_or_hung_child(self) -> None:
        from backends.agy.acp_client import (
            _AcpLogProgressTracker,
            _extract_cli_log_file_arg,
            _is_active_acp_log_line,
            _parse_ps_descendants,
        )

        # 1. Pure unit checks: log line classification, rotation/truncation, and ps descendant parsing.
        self.assertTrue(
            _is_active_acp_log_line(
                "I1229 15:24:13.235 393 http_helpers.go:974] URL: https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse Trace: 0x1"
            )
        )
        self.assertTrue(_is_active_acp_log_line("I1229 15:24:12.373 69 server.go:1563] Created conversation abc"))
        for noise in (
            "I1229 14:14:05.820 4845 http_helpers.go:974] URL: https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist Trace: 0x1",
            "I1229 14:14:06.226 4844 http_helpers.go:974] URL: https://daily-cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels Trace: 0x2",
            "I1229 14:06:07.648 4686 server.go:9692] [RemoteControl] Mendel flags or policy changed",
            "I1229 13:36:52.705 3590 browser.go:414] token refreshed, new expiry=2026-12-29",
            "E1229 14:05:12.857 100 errorreport.go:271] Failed to poll ListExperiments",
        ):
            self.assertFalse(_is_active_acp_log_line(noise), msg=f"Housekeeping line misclassified as active: {noise}")

        # Rotation/truncation & missing-file graceful degradation on _AcpLogProgressTracker.
        rot_log = self.root / "rotating.log"
        tracker = _AcpLogProgressTracker(rot_log)
        self.assertFalse(tracker.has_progress())  # missing file does not crash
        rot_log.write_text("I1229 00:00:01 1 http_helpers.go] URL: ...:loadCodeAssist\n", encoding="utf-8")
        self.assertFalse(tracker.has_progress())
        with open(rot_log, "a", encoding="utf-8") as fh:
            fh.write("I1229 00:00:02 1 http_helpers.go] URL: ...:streamGenerateContent?alt=sse\n")
        self.assertTrue(tracker.has_progress())
        self.assertFalse(tracker.has_progress())  # already consumed
        # Truncate and write fresh active line -> resets offset cleanly.
        rot_log.write_text("I1229 00:00:03 1 server.go] Created conversation child-1\n", encoding="utf-8")
        self.assertTrue(tracker.has_progress())

        # Large >1MB burst: drains to EOF in one call (catches tail active line AND leaves no stale carryover).
        burst_noise = ("I1229 00:00:04 1 http_helpers.go] URL: ...:loadCodeAssist\n") * 22_000
        with open(rot_log, "a", encoding="utf-8") as fh:
            fh.write(burst_noise)
            fh.write("I1229 00:00:05 1 http_helpers.go] URL: ...:streamGenerateContent?alt=sse\n")
        self.assertTrue(tracker.has_progress())
        self.assertFalse(tracker.has_progress())  # fully drained; no stale carryover

        with open(rot_log, "a", encoding="utf-8") as fh:
            fh.write("I1229 00:00:06 1 http_helpers.go] URL: ...:streamGenerateContent?alt=sse\n")
            fh.write(burst_noise)
        self.assertTrue(tracker.has_progress())
        self.assertFalse(tracker.has_progress())  # drained past trailing >1MB noise too

        # ps tree parser handles grandchildren, zombies, and cyclic malformed ps rows.
        ps_sample = "\n".join([
            "  100     1 Ss   0:01.00",
            "  200   100 Ss+  0:00.10",  # direct child (detached session)
            "  300   200 R    0:04.25",  # grandchild actively running
            "  301   200 Z+   0:00.00",  # zombie must be ignored
            "  400   999 S    0:00.50",  # unrelated tree
            "  500   501 S    0:00.01",  # synthetic cycle
            "  501   500 S    0:00.01",
        ])
        self.assertEqual(_parse_ps_descendants(ps_sample, 100), ((200, "0:00.10"), (300, "0:04.25")))
        self.assertEqual(_parse_ps_descendants(ps_sample, 500), ((501, "0:00.01"),))
        self.assertEqual(_parse_ps_descendants(ps_sample, 99999), ())

        # 1c. Linux /proc/<pid>/stat parser handles spaces/parens in comm, excludes zombies/dead, and sums utime+stime ticks.
        from backends.agy.acp_client import _parse_proc_stat_entry, _snapshot_proc_descendants

        fake_proc = self.root / "fake_proc"
        fake_proc.mkdir()
        proc_entries = {
            "100": "100 (agy acp) S 1 100 100 0 -1 4194304 0 0 0 0 10 2 0 0 20 0 1 0 100",
            "200": "200 (python3 (worker)) R 100 200 200 0 -1 4194304 0 0 0 0 15 4 0 0 20 0 1 0 200",
            "201": "201 (zombie proc) Z 100 201 201 0 -1 4194304 0 0 0 0 0 0 0 0 20 0 1 0 201",
            "202": "202 (dead proc) X 100 202 202 0 -1 4194304 0 0 0 0 1 0 0 0 20 0 1 0 202",
            "300": "300 (swift build) R 200 300 300 0 -1 4194304 0 0 0 0 42 8 0 0 20 0 1 0 300",
            "400": "400 (unrelated) S 999 400 400 0 -1 4194304 0 0 0 0 99 1 0 0 20 0 1 0 400",
        }
        for pid_str, content in proc_entries.items():
            pdir = fake_proc / pid_str
            pdir.mkdir()
            (pdir / "stat").write_text(content, encoding="ascii")
        (fake_proc / "203").mkdir()  # vanished PID mid-scan (missing stat file)
        (fake_proc / "cpuinfo").write_text("processor : 0\n", encoding="ascii")
        self.assertIsNone(_parse_proc_stat_entry("malformed line"))
        self.assertEqual(
            _snapshot_proc_descendants(100, proc_root=fake_proc),
            ((200, "19"), (300, "50")),
        )
        self.assertIsNone(_snapshot_proc_descendants(100, proc_root=self.root / "missing_proc"))

        # 2. End-to-end with fake ACP server:
        acp_log = self.root / "worker-acp.log"
        client = AgyAcpClient(
            cwd=self.worktree,
            cmd_override=[sys.executable, "-u", str(self.server_script)],
            cli_log_file=acp_log,
        )
        try:
            client.start()
            sid = client.new_session(cwd=self.worktree)

            # 2a. Silent stdout + active subagent streamGenerateContent log entries survives well past idle_timeout!
            turn_active = client.prompt(
                sid,
                f"SILENT_LOG_WORK:{acp_log}|10|60|active",
                policy=DenyAllPolicy(),
                timeout=None,
                idle_timeout=0.25,
            )
            self.assertEqual(turn_active.stop_reason, "end_turn")
            self.assertEqual(turn_active.text, "LOG_WORK_DONE=active:10")

            # 2b. Warm client reuse: Turn 1's prior log entries + Turn 2 housekeeping-only log lines MUST still trip idle_timeout!
            with self.assertRaises(AcpTimeoutError) as hk_ctx:
                client.prompt(
                    sid,
                    f"SILENT_LOG_WORK:{acp_log}|12|60|housekeeping",
                    policy=DenyAllPolicy(),
                    timeout=None,
                    idle_timeout=0.22,
                )
            self.assertEqual(hk_ctx.exception.reason, "idle_timeout")
            self.assertIn("stalled with no activity", str(hk_ctx.exception))

            # 2c. Silent stdout + active child process in its own session (setsid) survives past idle_timeout!
            sid_child = client.new_session(cwd=self.worktree)
            turn_child = client.prompt(
                sid_child,
                "SILENT_CHILD_ACTIVE:560",
                policy=DenyAllPolicy(),
                timeout=None,
                idle_timeout=0.32,
            )
            self.assertEqual(turn_child.stop_reason, "end_turn")
            self.assertEqual(turn_child.text, "CHILD_ACTIVE_DONE")

            # 2d. Silent stdout + frozen/hung child process (zero CPU delta) aborts on schedule at idle_timeout,
            #     even when one `ps` probe fails mid-wait (must not wipe baseline into false liveness).
            sid_hung = client.new_session(cwd=self.worktree)
            from backends.agy import acp_client as _acp_mod

            real_snap = _acp_mod._snapshot_descendant_processes
            snap_calls = [0]

            def _flaky_snap(root_pid: int):
                snap_calls[0] += 1
                if snap_calls[0] == 2:
                    return None
                return real_snap(root_pid)

            with mock.patch.object(_acp_mod, "_snapshot_descendant_processes", side_effect=_flaky_snap):
                with self.assertRaises(AcpTimeoutError) as hung_ctx:
                    client.prompt(
                        sid_hung,
                        "SILENT_CHILD_HUNG",
                        policy=DenyAllPolicy(),
                        timeout=None,
                        idle_timeout=0.28,
                    )
            self.assertEqual(hung_ctx.exception.reason, "idle_timeout")

            # 2d2. Stop event arriving during a slow liveness probe resolves as cancelled (not total_timeout/idle_timeout).
            sid_cancel_probe = client.new_session(cwd=self.worktree)
            stop_during_probe = threading.Event()

            def _slow_snap_sets_stop(root_pid: int):
                stop_during_probe.set()
                time.sleep(0.18)
                return ()

            with mock.patch.object(_acp_mod, "_snapshot_descendant_processes", side_effect=_slow_snap_sets_stop):
                with self.assertRaises(AcpTimeoutError) as cancel_probe_ctx:
                    client.prompt(
                        sid_cancel_probe,
                        "HANG_FOREVER",
                        policy=DenyAllPolicy(),
                        timeout=0.15,
                        idle_timeout=0.12,
                        stop=stop_during_probe,
                    )
            self.assertEqual(cancel_probe_ctx.exception.reason, "cancelled")

            # 2e. max_silent_timeout caps continuous stdout silence even while active log entries keep arriving!
            sid_cap = client.new_session(cwd=self.worktree)
            with self.assertRaises(AcpTimeoutError) as silent_cap_ctx:
                client.prompt(
                    sid_cap,
                    f"SILENT_LOG_WORK:{acp_log}|20|60|active",
                    policy=DenyAllPolicy(),
                    timeout=None,
                    idle_timeout=0.25,
                    max_silent_timeout=0.45,
                )
            self.assertEqual(silent_cap_ctx.exception.reason, "idle_timeout")
            self.assertIn("max silent duration", str(silent_cap_ctx.exception))

            # 2f. Explicit hard total timeout still takes precedence over active log probes!
            sid_hard = client.new_session(cwd=self.worktree)
            with self.assertRaises(AcpTimeoutError) as hard_ctx:
                client.prompt(
                    sid_hard,
                    f"SILENT_LOG_WORK:{acp_log}|20|60|active",
                    policy=DenyAllPolicy(),
                    timeout=0.30,
                    idle_timeout=0.25,
                )
            self.assertEqual(hard_ctx.exception.reason, "total_timeout")

            # 2g. client.close() also reaps detached setsid() descendant processes (no leaked orphans).
            sid_det = client.new_session(cwd=self.worktree)
            det_pid_file = self.root / "detached.pid"
            det_turn = client.prompt(sid_det, f"SILENT_CHILD_DETACHED:{det_pid_file}", policy=DenyAllPolicy())
            detached_pid = int(det_pid_file.read_text(encoding="utf-8").strip())
            self.assertIn(f"DETACHED_PID={detached_pid}", det_turn.text)
            os.kill(detached_pid, 0)  # alive before close()
        finally:
            client.close()
        # Detached child must be gone after close()!
        with self.assertRaises(ProcessLookupError):
            os.kill(detached_pid, 0)
        # Caller-supplied cli_log_file is never deleted by client.close().
        self.assertTrue(acp_log.exists())

        # 3. Auto-allocated temp --cli_log_file lifecycle & cleanup (including failed start).
        self.assertEqual(_extract_cli_log_file_arg(["--cli_log_file", "/tmp/a.log"]), Path("/tmp/a.log"))
        self.assertEqual(_extract_cli_log_file_arg(["--log-file=/tmp/b.log"]), Path("/tmp/b.log"))
        self.assertIsNone(_extract_cli_log_file_arg(["--disable-telemetry"]))

        auto_client = AgyAcpClient(binary="/nonexistent/agy-binary-for-test", cwd=self.worktree, cli_dir_name=None)
        # Calling _build_command() directly without start() allocates no temp file.
        self.assertNotIn("--cli_log_file", auto_client._build_command())
        self.assertIsNone(auto_client._active_log_file)

        captured_log_paths: list[Path] = []
        orig_build = auto_client._build_command

        def _spy_build() -> list[str]:
            cmd = orig_build()
            p = _extract_cli_log_file_arg(cmd)
            if p is not None:
                captured_log_paths.append(p)
                self.assertTrue(p.exists())
                self.assertEqual(p.stat().st_mode & 0o777, 0o600)
            return cmd

        with mock.patch.object(auto_client, "_build_command", side_effect=_spy_build):
            with self.assertRaises(FileNotFoundError):
                auto_client.start()
        self.assertEqual(len(captured_log_paths), 1)
        # Owned temp log file is cleaned up even when Popen fails!
        self.assertFalse(captured_log_paths[0].exists())

        # Extra-arg --cli_log_file is respected without duplicating the flag or deleting caller's file,
        # and takes precedence consistently with _build_command() even if cli_log_file= was also given.
        user_extra_log = self.root / "extra-arg.log"
        user_extra_log.write_text("", encoding="utf-8")
        extra_client = AgyAcpClient(
            binary="/nonexistent/agy-binary-for-test",
            cwd=self.worktree,
            cli_dir_name=None,
            cli_log_file=self.root / "ignored-explicit.log",
            extra_args=("--cli_log_file", str(user_extra_log)),
        )
        seen_active_log: list[Path | None] = []
        orig_extra_build = extra_client._build_command

        def _spy_extra_build() -> list[str]:
            seen_active_log.append(extra_client._active_log_file)
            return orig_extra_build()

        with mock.patch.object(extra_client, "_build_command", side_effect=_spy_extra_build):
            with self.assertRaises(FileNotFoundError):
                extra_client.start()
        self.assertEqual(seen_active_log, [user_extra_log])
        self.assertEqual(extra_client._build_command().count("--cli_log_file"), 1)
        self.assertTrue(user_extra_log.exists())

    def test_completion_grace_cancels_hung_turn_ignores_external_liveness_and_reaps_detached_child(self) -> None:
        from backends.agy.acp_client import is_transient_acp_error

        acp_log = self.root / "grace-acp.log"
        client = AgyAcpClient(
            cwd=self.worktree,
            cmd_override=[sys.executable, "-u", str(self.server_script)],
            cli_log_file=acp_log,
        )
        detached_pid = 0
        try:
            client.start()
            sid = client.new_session(cwd=self.worktree)

            # 1. Hung detached child (simulating TCC-blocked command) after completion submission:
            #    triggers completion_grace promptly instead of waiting 30s idle_timeout; close() reaps child.
            pid_file = self.root / "grace-detached.pid"
            submitted_box: list[float | None] = [None]

            def _mark_on_closing(su: dict) -> None:
                if su.get("sessionUpdate") == "agent_message_chunk" and submitted_box[0] is None:
                    submitted_box[0] = time.monotonic()

            t0 = time.monotonic()
            with self.assertRaises(AcpTimeoutError) as grace_ctx:
                client.prompt(
                    sid,
                    f"DETACHED_HUNG:{pid_file}|ignore_cancel",
                    policy=DenyAllPolicy(),
                    timeout=None,
                    idle_timeout=30.0,
                    on_update=_mark_on_closing,
                    completion_submitted_at=lambda: submitted_box[0],
                    completion_grace_timeout=0.22,
                )
            elapsed = time.monotonic() - t0
            self.assertEqual(grace_ctx.exception.reason, "completion_grace")
            self.assertFalse(is_transient_acp_error(grace_ctx.exception))
            self.assertLess(elapsed, 3.0)
            detached_pid = int(pid_file.read_text(encoding="utf-8").strip())
            os.kill(detached_pid, 0)  # still alive until close() reaps process tree

            # 2. Active ACP log entries (like post-submit :streamGenerateContent) do NOT extend completion_grace.
            sid_log = client.new_session(cwd=self.worktree)
            submitted_now = time.monotonic()
            t1 = time.monotonic()
            with self.assertRaises(AcpTimeoutError) as log_grace_ctx:
                client.prompt(
                    sid_log,
                    f"SILENT_LOG_WORK:{acp_log}|20|50|active",
                    policy=DenyAllPolicy(),
                    timeout=None,
                    idle_timeout=30.0,
                    completion_submitted_at=lambda: submitted_now,
                    completion_grace_timeout=0.20,
                )
            self.assertEqual(log_grace_ctx.exception.reason, "completion_grace")
            self.assertLess(time.monotonic() - t1, 2.0)

            # 3. Normal turn finishing before grace expires completes cleanly without premature cancel.
            sid_ok = client.new_session(cwd=self.worktree)
            submitted_ok: list[float | None] = [None]
            threading.Timer(0.05, lambda: submitted_ok.__setitem__(0, time.monotonic())).start()
            ok_turn = client.prompt(
                sid_ok,
                "STREAM_SLOW:3:40",
                policy=DenyAllPolicy(),
                timeout=None,
                idle_timeout=30.0,
                completion_submitted_at=lambda: submitted_ok[0],
                completion_grace_timeout=0.50,
            )
            self.assertEqual(ok_turn.stop_reason, "end_turn")
            self.assertEqual(ok_turn.text, "STREAM_DONE=3")

            # 4. Continuous noisy stdout frames after submission are still bounded by 3x grace cap.
            sid_noisy = client.new_session(cwd=self.worktree)
            submitted_noisy = time.monotonic()
            t_noisy = time.monotonic()
            with self.assertRaises(AcpTimeoutError) as noisy_ctx:
                client.prompt(
                    sid_noisy,
                    "STREAM_SLOW:40:40",
                    policy=DenyAllPolicy(),
                    timeout=None,
                    idle_timeout=30.0,
                    completion_submitted_at=lambda: submitted_noisy,
                    completion_grace_timeout=0.18,
                )
            self.assertEqual(noisy_ctx.exception.reason, "completion_grace")
            self.assertLess(time.monotonic() - t_noisy, 2.0)

            # 5. User stop event takes precedence over completion_grace and resolves as cancelled.
            sid_stop = client.new_session(cwd=self.worktree)
            stop_ev = threading.Event()
            threading.Timer(0.08, stop_ev.set).start()
            submitted_stop = time.monotonic()
            stop_turn = client.prompt(
                sid_stop,
                "HANG_FOREVER",
                policy=DenyAllPolicy(),
                timeout=None,
                idle_timeout=30.0,
                stop=stop_ev,
                completion_submitted_at=lambda: submitted_stop,
                completion_grace_timeout=2.0,
            )
            self.assertEqual(stop_turn.stop_reason, "cancelled")
        finally:
            client.close()

        # Detached child must be cleanly reaped by client.close().
        with self.assertRaises(ProcessLookupError):
            os.kill(detached_pid, 0)


if __name__ == "__main__":
    unittest.main()

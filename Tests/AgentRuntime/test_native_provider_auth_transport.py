"""Unit tests for native Codex OAuth/transport and Anthropic/Claude OAuth transport modules."""
from __future__ import annotations

import base64
import json
import os
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import MagicMock, patch

ROOT = Path(__file__).resolve().parents[2]
RUNTIME = ROOT / "Apps/MacApp/Runtime"
if str(RUNTIME) not in sys.path:
    sys.path.insert(0, str(RUNTIME))

import anthropic_transport as at
import codex_auth as ca
import codex_transport as ct


def _make_jwt(claims: dict) -> str:
    header = base64.urlsafe_b64encode(json.dumps({"alg": "none"}).encode()).decode().rstrip("=")
    payload = base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
    return f"{header}.{payload}.sig"


class CodexAuthTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.profile = Path(self.tmp.name) / "profile"
        self.profile.mkdir(mode=0o700)

    def test_status_is_strictly_readonly_and_never_reads_codex_cli(self) -> None:
        cli_home = Path(self.tmp.name) / "cli-codex"
        cli_home.mkdir()
        cli_jwt = _make_jwt({"exp": 4_102_444_800})
        (cli_home / "auth.json").write_text(
            json.dumps({"tokens": {"access_token": cli_jwt, "refresh_token": "rt_cli"}}),
            encoding="utf-8",
        )
        with patch.dict(os.environ, {"CODEX_HOME": str(cli_home), "HOME": self.tmp.name}, clear=False):
            status = ca.get_codex_auth_status(auth_dir=self.profile)
        self.assertFalse(status["logged_in"])
        self.assertFalse((self.profile / "auth.lock").exists())

    def test_save_status_and_locked_refresh_adopt_peer_rotation(self) -> None:
        expired_jwt = _make_jwt({"exp": 1000, "https://api.openai.com/auth": {"chatgpt_account_id": "acct_1"}})
        fresh_jwt = _make_jwt({"exp": 4_102_444_800, "https://api.openai.com/auth": {"chatgpt_account_id": "acct_1"}})

        ca.save_codex_tokens({"access_token": expired_jwt, "refresh_token": "rt_v1"}, auth_dir=self.profile)
        auth_path = self.profile / "auth.json"
        self.assertEqual(auth_path.stat().st_mode & 0o777, 0o600)
        self.assertTrue(ca.get_codex_auth_status(auth_dir=self.profile)["logged_in"])

        with patch.object(
            ca,
            "refresh_codex_oauth_pure",
            return_value={"access_token": fresh_jwt, "refresh_token": "rt_v2", "last_refresh": "2026-12-18T10:00:00Z"},
        ) as refresh_mock:
            creds = ca.resolve_codex_runtime_credentials(auth_dir=self.profile)
        refresh_mock.assert_called_once_with("rt_v1", timeout_seconds=20.0)
        self.assertEqual(creds["api_key"], fresh_jwt)
        stored = json.loads(auth_path.read_text(encoding="utf-8"))
        self.assertEqual(stored["providers"]["openai-codex"]["tokens"]["refresh_token"], "rt_v2")

        # Subsequent call with fresh token does not refresh again.
        with patch.object(ca, "refresh_codex_oauth_pure") as no_refresh:
            creds2 = ca.resolve_codex_runtime_credentials(auth_dir=self.profile)
        no_refresh.assert_not_called()
        self.assertEqual(creds2["api_key"], fresh_jwt)

    def test_browser_login_port_busy_and_timeout_error_codes(self) -> None:
        with patch.object(ca, "_ReusableLoopbackHTTPServer", side_effect=OSError("address in use")):
            with self.assertRaises(ca.CodexAuthError) as ctx:
                ca.codex_browser_login(open_browser=False)
        self.assertEqual(ctx.exception.code, "codex_browser_port_busy")

        class _IdleServer:
            server_address = ("127.0.0.1", 1455)
            timeout = 0.01

            def __init__(self, _addr, _handler):
                pass

            def handle_request(self):
                return None

            def server_close(self):
                return None

        with patch.object(ca, "_ReusableLoopbackHTTPServer", _IdleServer):
            with self.assertRaises(ca.CodexAuthError) as ctx:
                ca.codex_browser_login(open_browser=False, timeout_seconds=0.02)
        self.assertEqual(ctx.exception.code, "codex_browser_callback_timeout")


class CodexTransportTests(unittest.TestCase):
    def test_headers_extract_account_and_residency_for_official_endpoint_only(self) -> None:
        jwt = _make_jwt({
            "https://api.openai.com/auth": {
                "chatgpt_account_id": "acct_momo",
                "chatgpt_data_residency": "us",
            }
        })
        official_kwargs: dict = {"default_headers": {"User-Agent": "override-me", "X-Custom": "keep"}}
        ct.apply_required_codex_headers(official_kwargs, access_token=jwt, base_url="https://chatgpt.com/backend-api/codex")
        headers = official_kwargs["default_headers"]
        self.assertEqual(headers["ChatGPT-Account-ID"], "acct_momo")
        self.assertEqual(headers["x-openai-internal-codex-residency"], "us")
        self.assertEqual(headers["originator"], "momo-agent")
        self.assertEqual(headers["X-Custom"], "keep")

        proxy_kwargs: dict = {}
        ct.apply_required_codex_headers(proxy_kwargs, access_token=jwt, base_url="https://proxy.example.com/backend-api/codex")
        self.assertEqual(proxy_kwargs, {})

    def test_no_proxy_matching_handles_cidr_wildcard_and_ports(self) -> None:
        self.assertTrue(ct._host_matches_no_proxy("127.0.0.1", 8765, "127.0.0.0/8"))
        self.assertTrue(ct._host_matches_no_proxy("sub.local.test", 443, "*.local.test"))
        self.assertTrue(ct._host_matches_no_proxy("api.example.com", 8443, "api.example.com:8443"))
        self.assertFalse(ct._host_matches_no_proxy("api.example.com", 443, "api.example.com:8443"))
        self.assertTrue(ct._host_matches_no_proxy("anything.invalid", 443, "*"))

    def test_codex_completions_adapter_emits_typed_parts_and_assembles_tool_calls(self) -> None:
        captured: dict = {}

        def fake_responses_create(**kwargs):
            captured.update(kwargs)
            events = [
                SimpleNamespace(
                    type="response.output_item.added",
                    item=SimpleNamespace(type="function_call", id="fc_1", call_id="call_1", name="search_memory", arguments=""),
                ),
                SimpleNamespace(type="response.function_call_arguments.delta", item_id="fc_1", delta='{"query":"pipi"}'),
                SimpleNamespace(
                    type="response.output_item.done",
                    item=SimpleNamespace(type="function_call", id="fc_1", call_id="call_1", name="search_memory", arguments='{"query":"pipi"}'),
                ),
                SimpleNamespace(
                    type="response.completed",
                    response=SimpleNamespace(
                        status="completed",
                        output=None,
                        usage=SimpleNamespace(input_tokens=12, output_tokens=5, total_tokens=17),
                    ),
                ),
            ]

            class _Stream:
                def __iter__(self):
                    return iter(events)

                def close(self):
                    return None

            return _Stream()

        fake_client = SimpleNamespace(responses=SimpleNamespace(create=fake_responses_create))
        adapter = ct.CodexCompletionsAdapter(fake_client, "gpt-5.4")
        resp = adapter.create(
            model="gpt-5.4",
            messages=[
                {"role": "system", "content": "Be concise."},
                {"role": "user", "content": "Who is Pipi?"},
                {
                    "role": "assistant",
                    "content": "Checking.",
                    "tool_calls": [{"id": "c0", "type": "function", "function": {"name": "search_memory", "arguments": "{}"}}],
                },
                {"role": "tool", "tool_call_id": "c0", "content": "Pipi is a cat."},
            ],
            tools=[{"type": "function", "function": {"name": "search_memory", "description": "search", "parameters": {"type": "object", "properties": {}}}}],
            timeout=30,
        )
        self.assertEqual(captured["instructions"], "Be concise.")
        self.assertEqual(captured["input"][0], {"role": "user", "content": [{"type": "input_text", "text": "Who is Pipi?"}]})
        self.assertEqual(captured["input"][1], {"role": "assistant", "content": [{"type": "output_text", "text": "Checking."}]})
        self.assertEqual(captured["input"][2]["type"], "function_call")
        self.assertEqual(captured["input"][3], {"type": "function_call_output", "call_id": "c0", "output": "Pipi is a cat."})
        self.assertFalse(captured["store"])
        self.assertTrue(captured["stream"])
        self.assertEqual(resp.choices[0].finish_reason, "tool_calls")
        self.assertEqual(resp.choices[0].message.tool_calls[0].id, "call_1")
        self.assertEqual(resp.choices[0].message.tool_calls[0].function.name, "search_memory")
        self.assertEqual(resp.choices[0].message.tool_calls[0].function.arguments, '{"query":"pipi"}')
        self.assertEqual(resp.usage.total_tokens, 17)


class AnthropicTransportTests(unittest.TestCase):
    def test_oauth_token_classification(self) -> None:
        self.assertTrue(at.is_oauth_token("sk-ant-oat01-xyz"))
        self.assertTrue(at.is_oauth_token("eyJhbGciOi"))
        self.assertTrue(at.is_oauth_token("cc-token"))
        self.assertFalse(at.is_oauth_token("sk-ant-api03-xyz"))
        self.assertFalse(at.is_oauth_token("sk-ant-admin-xyz"))
        self.assertFalse(at.is_oauth_token(""))

    def test_build_anthropic_kwargs_normalizes_model_oauth_tools_and_thinking(self) -> None:
        kwargs = at.build_anthropic_kwargs(
            model="anthropic/claude-sonnet-4.6",
            messages=[
                {"role": "system", "content": "System instructions."},
                {"role": "user", "content": "Search now"},
                {
                    "role": "assistant",
                    "content": "   ",
                    "tool_calls": [{"id": "call:1", "type": "function", "function": {"name": "web_search", "arguments": '{"q":"hi"}'}}],
                },
                {"role": "tool", "tool_call_id": "call:1", "content": "result"},
            ],
            tools=[
                {
                    "type": "function",
                    "function": {
                        "name": "web_search",
                        "description": "Search web",
                        "parameters": {
                            "type": "object",
                            "properties": {"q": {"anyOf": [{"type": "string"}, {"type": "null"}]}},
                        },
                    },
                }
            ],
            max_tokens=1024,
            reasoning_config={"enabled": False},
            is_oauth=True,
        )
        self.assertEqual(kwargs["model"], "claude-sonnet-4-6")
        self.assertEqual(kwargs["system"][0]["text"], at._CLAUDE_CODE_SYSTEM_PREFIX)
        self.assertEqual(kwargs["tools"][0]["name"], "mcp__web_search")
        self.assertEqual(kwargs["tools"][0]["input_schema"]["properties"]["q"], {"type": "string"})
        self.assertEqual(kwargs["messages"][1]["content"][0]["name"], "mcp__web_search")
        self.assertEqual(kwargs["messages"][1]["content"][0]["id"], "call_1")
        self.assertEqual(kwargs["messages"][2]["content"][0]["tool_use_id"], "call_1")
        self.assertEqual(kwargs["thinking"], {"type": "disabled"})

        # Mandatory-thinking Claude family must omit thinking:disabled.
        fable = at.build_anthropic_kwargs(
            model="claude-fable-5",
            messages=[{"role": "user", "content": "Hi"}],
            tools=None,
            max_tokens=32,
            reasoning_config={"enabled": False},
            is_oauth=True,
        )
        self.assertNotIn("thinking", fable)

    def test_read_claude_code_credentials_prefers_valid_over_expired(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cred_file = Path(tmp) / ".credentials.json"
            cred_file.write_text(
                json.dumps({
                    "claudeAiOauth": {
                        "accessToken": "sk-ant-oat-file-valid",
                        "refreshToken": "rt-file",
                        "expiresAt": 4_102_444_800_000,
                    }
                }),
                encoding="utf-8",
            )
            expired_kc = {
                "claudeAiOauth": {
                    "accessToken": "sk-ant-oat-kc-expired",
                    "refreshToken": "rt-kc",
                    "expiresAt": 1_000,
                }
            }
            with patch.dict(os.environ, {"CLAUDE_CONFIG_DIR": tmp}, clear=False), \
                    patch.object(at, "_read_keychain_payload", return_value=expired_kc):
                creds = at.read_claude_code_credentials()
        self.assertIsNotNone(creds)
        self.assertEqual(creds["accessToken"], "sk-ant-oat-file-valid")

    def test_create_anthropic_message_streams_and_falls_back_when_unsupported(self) -> None:
        final_msg = SimpleNamespace(content=[SimpleNamespace(type="text", text="streamed")])

        class _FakeStream:
            _raw_stream = None

            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

            def __iter__(self):
                yield SimpleNamespace(type="message_stop")

            def get_final_message(self):
                return final_msg

        client = SimpleNamespace(messages=SimpleNamespace(stream=MagicMock(return_value=_FakeStream()), create=MagicMock()))
        res = at.create_anthropic_message(client, {"model": "claude-sonnet-4-6", "messages": []})
        self.assertIs(res, final_msg)
        client.messages.create.assert_not_called()

        fallback_msg = SimpleNamespace(content=[SimpleNamespace(type="text", text="created")])
        fallback_client = SimpleNamespace(
            messages=SimpleNamespace(
                stream=MagicMock(side_effect=RuntimeError("stream not supported on endpoint")),
                create=MagicMock(return_value=fallback_msg),
            )
        )
        res2 = at.create_anthropic_message(fallback_client, {"model": "claude-sonnet-4-6", "messages": []})
        self.assertIs(res2, fallback_msg)


if __name__ == "__main__":
    unittest.main()

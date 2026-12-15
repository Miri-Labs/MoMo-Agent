"""Self-verification unit tests for structural guardrail helpers in check-architecture-invariants.py.

Ensures static architecture checkers remain falsifiable by testing both synthetic buggy
mutations (must go RED) and compliant code (must stay GREEN).
"""
from __future__ import annotations

import importlib.util
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
INVARIANTS_PATH = ROOT / "Tests/Support/check-architecture-invariants.py"

_SPEC = importlib.util.spec_from_file_location("check_architecture_invariants", INVARIANTS_PATH)
assert _SPEC is not None and _SPEC.loader is not None
INV = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(INV)


class TestArchitectureInvariantHelpers(unittest.TestCase):
    def test_extract_python_function_survives_reordering_and_nested_helpers(self) -> None:
        source = """
class Store:
    def alpha(self):
        return 1

    def helper_inserted_between(self):
        return 2

    async def beta(self):
        return "ok"

def top_level():
    def inner():
        return 42
    return inner()
"""
        alpha = INV._extract_python_function(source, "alpha", class_name="Store")
        self.assertIsNotNone(alpha)
        self.assertIn("return 1", alpha)
        self.assertNotIn("helper_inserted_between", alpha)

        beta = INV._extract_python_function(source, "beta", class_name="Store")
        self.assertIsNotNone(beta)
        self.assertIn('return "ok"', beta)

        top = INV._extract_python_function(source, "top_level")
        self.assertIsNotNone(top)
        self.assertIn("return inner()", top)
        self.assertIsNone(INV._extract_python_function(source, "missing_fn"))

    def test_has_swift_call_site_rejects_declarations_comments_and_strings(self) -> None:
        decl_only = """
final class EarphoneCaptureRuntime {
    // acquireAudioSessionLease(id: uuid)
    /* nested /* acquireAudioSessionLease(id: uuid) */ comment */
    let hint = "acquireAudioSessionLease(id: uuid)"
    let multi = \"\"\"
    acquireAudioSessionLease(id: uuid)
    \"\"\"
    public func acquireAudioSessionLease(id: UUID) async -> UUID { id }
    nonisolated func releaseAudioSessionLease(id: UUID) {}
}
"""
        self.assertFalse(INV._has_swift_call_site(decl_only, "acquireAudioSessionLease"))
        self.assertFalse(INV._has_swift_call_site(decl_only, "releaseAudioSessionLease"))

        invoked = """
final class Bridge {
    func start() async {
        await runtime?.acquireAudioSessionLease(
            id: leaseID
        )
    }
}
"""
        self.assertTrue(INV._has_swift_call_site(invoked, "acquireAudioSessionLease"))
        self.assertFalse(INV._has_swift_call_site(invoked, "releaseAudioSessionLease"))

    def test_uncached_per_request_sqlite_ddl_sweep_catches_direct_and_delegated_ddl(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            macapp = Path(tmp)
            ctx = macapp / "Context"
            rt = macapp / "Runtime"
            ctx.mkdir(parents=True)
            rt.mkdir(parents=True)

            # Buggy 1: direct executescript in per-request opener
            (ctx / "bad_direct.py").write_text(
                "import sqlite3\n"
                "def _open_db(path):\n"
                "    conn = sqlite3.connect(str(path))\n"
                "    conn.executescript('CREATE TABLE IF NOT EXISTS t(id TEXT);')\n"
                "    return conn\n",
                encoding="utf-8",
            )
            # Buggy 2: delegated uncached ensure_*_schema across modules (PR #340 shape)
            (rt / "store.py").write_text(
                "def ensure_feedback_schema(conn):\n"
                "    conn.executescript('CREATE TABLE IF NOT EXISTS f(id TEXT);')\n",
                encoding="utf-8",
            )
            (ctx / "bad_delegated.py").write_text(
                "import sqlite3\n"
                "from store import ensure_feedback_schema\n"
                "def _open_conv(path):\n"
                "    conn = sqlite3.connect(str(path))\n"
                "    ensure_feedback_schema(conn)\n"
                "    return conn\n",
                encoding="utf-8",
            )
            # Good 1: cached in opener
            (ctx / "good_cached.py").write_text(
                "import sqlite3\n"
                "_FOO_SCHEMA_READY_PATHS = set()\n"
                "def _open_cached(path):\n"
                "    conn = sqlite3.connect(str(path))\n"
                "    if str(path) not in _FOO_SCHEMA_READY_PATHS:\n"
                "        conn.executescript('CREATE TABLE IF NOT EXISTS g(id TEXT);')\n"
                "        _FOO_SCHEMA_READY_PATHS.add(str(path))\n"
                "    return conn\n",
                encoding="utf-8",
            )
            # Good 2: long-lived singleton __init__
            (rt / "good_singleton.py").write_text(
                "import sqlite3\n"
                "class SingletonStore:\n"
                "    def __init__(self, path):\n"
                "        self.db = sqlite3.connect(str(path))\n"
                "        self.db.executescript('CREATE TABLE IF NOT EXISTS s(id TEXT);')\n",
                encoding="utf-8",
            )

            violations = INV._find_uncached_per_request_sqlite_ddl_violations(macapp)
            joined = "\n".join(violations)
            self.assertEqual(len(violations), 2, joined)
            self.assertIn("bad_direct.py", joined)
            self.assertIn("bad_delegated.py", joined)

            # Fix the delegated helper itself with a schema-ready cache -> violation clears
            (rt / "store.py").write_text(
                "_FEEDBACK_SCHEMA_READY_KEYS = set()\n"
                "def ensure_feedback_schema(conn, key='default'):\n"
                "    if key in _FEEDBACK_SCHEMA_READY_KEYS:\n"
                "        return\n"
                "    conn.executescript('CREATE TABLE IF NOT EXISTS f(id TEXT);')\n"
                "    _FEEDBACK_SCHEMA_READY_KEYS.add(key)\n",
                encoding="utf-8",
            )
            violations_after = INV._find_uncached_per_request_sqlite_ddl_violations(macapp)
            self.assertEqual(len(violations_after), 1)
            self.assertIn("bad_direct.py", violations_after[0])

    def test_runtime_momo_choices_flat_regex_guard_catches_backtick_and_tilde_regexes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            rt = Path(tmp)
            (rt / "bad_regex.py").write_text(
                "import re\n"
                r'_BAD_1 = re.compile(r"```momo-choices\s*([\s\S]*?)```", re.IGNORECASE)' "\n"
                r'_BAD_2 = re.compile(r"(?<![`~])(`{3,}|~{3,})[ \t]*(?:language-)?momo-choices[\s\S]*?\1", re.IGNORECASE)' "\n",
                encoding="utf-8",
            )
            (rt / "good_scanner.py").write_text(
                "import re\n"
                r'_LINE_FENCE_RE = re.compile(r"^ {0,3}(`{3,}|~{3,})(.*)$")' "\n"
                'def is_choice(lang): return lang == "momo-choices"\n',
                encoding="utf-8",
            )
            violations = INV._find_runtime_momo_choices_flat_regex_violations(rt)
            self.assertEqual(len(violations), 2, violations)
            self.assertTrue(all("bad_regex.py" in v for v in violations))

    def test_phone_notifications_open_restores_final_target_falsifiable(self) -> None:
        buggy = """
        func open(_ target: Target) {
            if target.kind == "final" {
                openConversation()
            } else {
                restoreTarget()
            }
        }
        """
        fixed = """
        func open(_ target: Target) {
            if target.kind == "final" {
                openConversation()
                restoreTarget()
            } else {
                restoreTarget()
            }
        }
        """
        self.assertFalse(INV._phone_notifications_open_restores_final_target(buggy))
        self.assertTrue(INV._phone_notifications_open_restores_final_target(fixed))

    def test_android_cleartext_and_strings_guards_are_falsifiable(self) -> None:
        permissive_xml = '<network-security-config><base-config cleartextTrafficPermitted="true"/></network-security-config>'
        bad_kt = "OkHttpClient.Builder().addInterceptor(guard).build()"
        good_kt = (
            "OkHttpClient.Builder()"
            ".addNetworkInterceptor(guard)"
            ".followRedirects(false)"
            ".followSslRedirects(false).build()"
        )
        self.assertEqual(len(INV._find_android_cleartext_guard_violations(permissive_xml, bad_kt)), 2)
        self.assertEqual(INV._find_android_cleartext_guard_violations(permissive_xml, good_kt), [])

        with tempfile.TemporaryDirectory() as tmp:
            res = Path(tmp) / "res"
            (res / "values").mkdir(parents=True)
            (res / "values-zh-rCN").mkdir(parents=True)
            (res / "values/strings.xml").write_text(
                '<resources><string name="hello">Hi %1$s</string><string name="pad">trailing </string></resources>',
                encoding="utf-8",
            )
            (res / "values-zh-rCN/strings.xml").write_text(
                '<resources><string name="hello">你好 %1$d</string></resources>',
                encoding="utf-8",
            )
            violations = INV._find_android_strings_violations(res)
            joined = "\n".join(violations)
            self.assertIn("unquoted leading/trailing whitespace", joined)
            self.assertIn("missing 1 key(s)", joined)
            self.assertIn("placeholder mismatch", joined)

    def test_unsafe_add_dir_guard_tracks_aliases_and_chained_attrs(self) -> None:
        buggy = """
def build(self):
    dirs = (self.gateway.data,)
    return launch(add_dirs=dirs)
"""
        clean = """
def build(self, workspace):
    return launch(add_dirs=[workspace])
"""
        self.assertTrue(INV._find_unsafe_add_dir_violations(buggy, "backends/agy/x.py"))
        self.assertEqual(INV._find_unsafe_add_dir_violations(clean, "backends/agy/x.py"), [])

    def test_chat_feedback_ast_and_js_invariants_are_falsifiable(self) -> None:
        # 1. Hot-injected Python assignment check rejects comments and requires actual literal membership.
        comment_only = '# hot_injected = {"USER.md", "MEMORY.md", "PROACTIVE_PREFERENCES.md", "LEARNINGS.md"}\nhot_injected = {"USER.md"}\n'
        self.assertEqual(INV._ast_extract_assigned_string_set(comment_only, "hot_injected"), {"USER.md"})
        valid_py = 'hot_injected = {"USER.md", "MEMORY.md", "PROACTIVE_PREFERENCES.md", "LEARNINGS.md"}\n'
        self.assertEqual(
            INV._ast_extract_assigned_string_set(valid_py, "hot_injected"),
            {"USER.md", "MEMORY.md", "PROACTIVE_PREFERENCES.md", "LEARNINGS.md"},
        )

        # 2. JS/TS momoMemoryPromptBlock check handles TS object params and rejects commented-out readMd calls.
        buggy_js = """
        // readMd('LEARNINGS.md', 8000)
        export function momoMemoryPromptBlock(options: { includeBriefing?: boolean } = {}): string {
            const a = readMd('USER.md', 2400);
            // const b = readMd('LEARNINGS.md', 8000);
            if (['USER.MD'].includes(entry.name.toUpperCase())) return '';
        }
        """
        r_bug, e_bug = INV._extract_js_momo_memory_hot_files(buggy_js)
        self.assertEqual(r_bug, {"USER.md"})
        self.assertEqual(e_bug, {"USER.MD"})

        # 3. list_learned_preferences AST check survives reordering/length growth and rejects writes.
        reordered_ok = (
            "def list_learned_preferences(data_dir):\n"
            + ("    _pad = 1\n" * 120)
            + "    conn = _open_conversation_db(data_dir, readonly=True)\n"
            + "    return conn.execute('SELECT * FROM feedback_learned_rules').fetchall()\n"
        )
        self.assertEqual(
            INV._find_list_learned_preferences_read_only_violations(
                reordered_ok,
                "# comment mentioning mark_feedback_distilled is fine\ndef synth(): return 1\n",
                "from chat_feedback_store import list_learned_preferences\n",
            ),
            [],
        )
        buggy_rw = (
            "def list_learned_preferences(data_dir):\n"
            "    conn = _open_conversation_db(data_dir, readonly=False)\n"
            "    sync_user_markdown_deletions(data_dir)\n"
            "    return []\n"
        )
        rw_violations = INV._find_list_learned_preferences_read_only_violations(
            buggy_rw,
            "def synth(): mark_feedback_distilled('/tmp')\n",
            "pass\n",
        )
        self.assertGreaterEqual(len(rw_violations), 4, rw_violations)

        # 4. android-bridge.js IGNORED_EVENTS parser rejects comment-only mentions.
        buggy_bridge = """
        // 'bubbleRegions', 'pressedBubble', 'syncEntryScroll'
        const IGNORED_EVENTS = new Set(['pressedBubble']);
        """
        ev_bug, plat_bug = INV._extract_js_ignored_events(buggy_bridge)
        self.assertEqual(ev_bug, {"pressedBubble"})
        self.assertFalse(plat_bug)

        ok_bridge = """
        document.documentElement.dataset.platform = 'android';
        const IGNORED_EVENTS = new Set(['bubbleRegions', 'pressedBubble', 'syncEntryScroll']);
        """
        ev_ok, plat_ok = INV._extract_js_ignored_events(ok_bridge)
        self.assertEqual(ev_ok, {"bubbleRegions", "pressedBubble", "syncEntryScroll"})
        self.assertTrue(plat_ok)


if __name__ == "__main__":
    unittest.main()

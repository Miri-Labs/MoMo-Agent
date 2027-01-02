"""Self-verification unit tests for structural guardrail helpers in check-architecture-invariants.py.

Ensures static architecture checkers remain falsifiable by testing both synthetic buggy
mutations (must go RED) and compliant code (must stay GREEN).
"""
from __future__ import annotations

import ast
import contextlib
import importlib.util
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
INVARIANTS_PATH = ROOT / "Tests/Support/check-architecture-invariants.py"

_SPEC = importlib.util.spec_from_file_location("check_architecture_invariants", INVARIANTS_PATH)
assert _SPEC is not None and _SPEC.loader is not None
INV = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(INV)


_ITER_WRAPPERS = frozenset({"sorted", "reversed", "list", "tuple", "set", "enumerate", "iter"})


def _inspect_main_inline_invariants(
    tree: ast.Module,
    allowed_helpers: frozenset[str] | None = None,
) -> tuple[int, int, list[int]]:
    """Return `(raw_substring_checks, total_check_refs, non_helper_failure_lines)` inside `main()`."""
    main_fn = next(node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name == "main")
    local_defs = {
        n.name
        for n in ast.walk(main_fn)
        if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef)) and n is not main_fn
    }

    def is_helper_call(expr: ast.AST) -> bool:
        if not (isinstance(expr, ast.Call) and isinstance(expr.func, ast.Name)):
            return False
        name = expr.func.id
        if name in local_defs:
            return False
        if allowed_helpers is not None:
            return name in allowed_helpers
        return name.startswith("_find_") and name.endswith("_violations")

    def is_derived(expr: ast.AST, hvars: frozenset[str]) -> bool:
        if is_helper_call(expr) or (isinstance(expr, ast.Name) and expr.id in hvars):
            return True
        if isinstance(expr, ast.NamedExpr):
            return is_derived(expr.value, hvars)
        if isinstance(expr, ast.BinOp) and isinstance(expr.op, ast.Add):
            return is_derived(expr.left, hvars) and is_derived(expr.right, hvars)
        if (
            isinstance(expr, ast.Call)
            and isinstance(expr.func, ast.Name)
            and expr.func.id in _ITER_WRAPPERS
            and expr.args
        ):
            return is_derived(expr.args[0], hvars)
        if isinstance(expr, (ast.GeneratorExp, ast.ListComp)) and len(expr.generators) == 1:
            return is_derived(expr.generators[0].iter, hvars)
        return False

    def is_empty_list(expr: ast.AST | None) -> bool:
        return (isinstance(expr, ast.List) and not expr.elts) or (
            isinstance(expr, ast.Call) and isinstance(expr.func, ast.Name) and expr.func.id == "list" and not expr.args
        )

    helper_fed: set[str] = set()
    tainted: set[str] = set()
    for node in ast.walk(main_fn):
        if isinstance(node, ast.Assign):
            if isinstance(node.value, ast.Name):
                tainted.add(node.value.id)
            for tgt in node.targets:
                if isinstance(tgt, ast.Name):
                    (helper_fed if is_derived(node.value, frozenset()) else (set() if is_empty_list(node.value) else tainted)).add(tgt.id)
                elif isinstance(tgt, ast.Subscript) and isinstance(tgt.value, ast.Name):
                    tainted.add(tgt.value.id)
        elif isinstance(node, ast.AnnAssign) and node.value is not None:
            if isinstance(node.value, ast.Name):
                tainted.add(node.value.id)
            if isinstance(node.target, ast.Name):
                (helper_fed if is_derived(node.value, frozenset()) else (set() if is_empty_list(node.value) else tainted)).add(node.target.id)
        elif isinstance(node, ast.NamedExpr):
            (helper_fed if is_derived(node.value, frozenset()) else tainted).add(node.target.id)
        elif isinstance(node, ast.AugAssign) and isinstance(node.target, ast.Name) and node.target.id != "FAILURES":
            (helper_fed if is_derived(node.value, frozenset()) else tainted).add(node.target.id)
        elif (
            isinstance(node, ast.Call)
            and isinstance(node.func, ast.Attribute)
            and isinstance(node.func.value, ast.Name)
            and node.func.value.id != "FAILURES"
            and node.func.attr in {"append", "extend", "insert"}
        ):
            if node.func.attr == "extend" and node.args and is_derived(node.args[0], frozenset()):
                helper_fed.add(node.func.value.id)
            else:
                tainted.add(node.func.value.id)
    helper_vars = frozenset(helper_fed - tainted)

    raw_substring_checks = 0
    total_check_refs = 0
    non_helper_failure_lines: list[int] = []
    allowed_failure_nodes: set[int] = set()

    def _is_syntax_handler(handler: ast.ExceptHandler) -> bool:
        t = handler.type
        if isinstance(t, ast.Name):
            return t.id == "SyntaxError"
        if isinstance(t, ast.Tuple) and t.elts:
            return all(isinstance(e, ast.Name) and e.id in {"SyntaxError", "ValueError"} for e in t.elts)
        return False

    class _Visitor(ast.NodeVisitor):
        def __init__(self) -> None:
            self.in_helper_loop = False
            self.in_syntax_except = False

        def visit_For(self, node: ast.For) -> None:
            if isinstance(node.iter, ast.Name) and node.iter.id == "FAILURES":
                allowed_failure_nodes.add(id(node.iter))
            self.visit(node.iter)
            prev = self.in_helper_loop
            self.in_helper_loop = prev or is_derived(node.iter, helper_vars)
            for s in node.body:
                self.visit(s)
            self.in_helper_loop = prev
            for s in node.orelse:
                self.visit(s)

        visit_AsyncFor = visit_For

        def visit_If(self, node: ast.If) -> None:
            if isinstance(node.test, ast.Name) and node.test.id == "FAILURES":
                allowed_failure_nodes.add(id(node.test))
            self.generic_visit(node)

        def visit_Try(self, node: ast.Try) -> None:
            for s in node.body:
                self.visit(s)
            for h in node.handlers:
                prev = self.in_syntax_except
                self.in_syntax_except = prev or _is_syntax_handler(h)
                for s in h.body:
                    self.visit(s)
                self.in_syntax_except = prev
            for s in (*node.orelse, *node.finalbody):
                self.visit(s)

        def visit_FunctionDef(self, node: ast.FunctionDef) -> None:
            prev_l, prev_s = self.in_helper_loop, self.in_syntax_except
            self.in_helper_loop = self.in_syntax_except = False
            for s in node.body:
                self.visit(s)
            self.in_helper_loop, self.in_syntax_except = prev_l, prev_s

        visit_AsyncFunctionDef = visit_FunctionDef

        def visit_AugAssign(self, node: ast.AugAssign) -> None:
            if (
                isinstance(node.target, ast.Name)
                and node.target.id == "FAILURES"
                and (self.in_syntax_except or is_derived(node.value, helper_vars))
            ):
                allowed_failure_nodes.add(id(node.target))
            self.generic_visit(node)

        def visit_Call(self, node: ast.Call) -> None:
            nonlocal raw_substring_checks
            if isinstance(node.func, ast.Name) and node.func.id == "check":
                if node.args and any(
                    isinstance(c, ast.Compare)
                    and any(isinstance(op, (ast.In, ast.NotIn)) for op in c.ops)
                    and isinstance(c.left, ast.Constant)
                    and isinstance(c.left.value, str)
                    for c in ast.walk(node.args[0])
                ):
                    raw_substring_checks += 1
            elif (
                isinstance(node.func, ast.Name)
                and node.func.id == "len"
                and len(node.args) == 1
                and isinstance(node.args[0], ast.Name)
                and node.args[0].id == "FAILURES"
            ):
                allowed_failure_nodes.add(id(node.args[0]))
            elif (
                isinstance(node.func, ast.Attribute)
                and isinstance(node.func.value, ast.Name)
                and node.func.value.id == "FAILURES"
                and (
                    (self.in_syntax_except and node.func.attr in {"append", "extend"})
                    or (node.func.attr == "append" and self.in_helper_loop)
                    or (node.func.attr == "extend" and node.args and is_derived(node.args[0], helper_vars))
                )
            ):
                allowed_failure_nodes.add(id(node.func.value))
            self.generic_visit(node)

        def visit_Name(self, node: ast.Name) -> None:
            nonlocal total_check_refs
            if node.id == "check":
                total_check_refs += 1
            elif node.id == "FAILURES" and id(node) not in allowed_failure_nodes:
                non_helper_failure_lines.append(node.lineno)

    visitor = _Visitor()
    for stmt in main_fn.body:
        visitor.visit(stmt)
    return raw_substring_checks, total_check_refs, non_helper_failure_lines


_FAILURE_ACCUM_TOKENS = ("violation", "error", "failure")
_SYNTAX_ERROR_NAMES = frozenset({"SyntaxError", "IndentationError"})
_BROAD_ERROR_NAMES = frozenset({"Exception", "BaseException"})


def _is_nonempty_str_expr(expr: ast.AST) -> bool:
    if isinstance(expr, ast.Constant):
        return isinstance(expr.value, str) and bool(expr.value)
    if isinstance(expr, ast.JoinedStr):
        return any(
            isinstance(v, ast.FormattedValue)
            or (isinstance(v, ast.Constant) and isinstance(v.value, str) and bool(v.value))
            for v in expr.values
        )
    if isinstance(expr, ast.BinOp) and isinstance(expr.op, ast.Add):
        return _is_nonempty_str_expr(expr.left) or _is_nonempty_str_expr(expr.right)
    return False


def _is_fail_closed_return_value(expr: ast.AST | None) -> bool:
    if expr is None:
        return False
    if isinstance(expr, ast.Constant) and expr.value is None:
        return True
    if _is_nonempty_str_expr(expr):
        return True
    if isinstance(expr, (ast.List, ast.Tuple, ast.Set)):
        return any(
            not isinstance(elt, ast.Starred) and _is_fail_closed_return_value(elt)
            for elt in expr.elts
        )
    if isinstance(expr, ast.BinOp) and isinstance(expr.op, ast.Add):
        return _is_fail_closed_return_value(expr.left) or _is_fail_closed_return_value(expr.right)
    return False


def _is_failure_accum_name(expr: ast.AST) -> bool:
    return isinstance(expr, ast.Name) and any(tok in expr.id.lower() for tok in _FAILURE_ACCUM_TOKENS)


def _stmts_fail_closed(stmts: list[ast.stmt]) -> bool:
    for stmt in stmts:
        if isinstance(stmt, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            continue
        if isinstance(stmt, ast.Raise):
            return True
        if isinstance(stmt, ast.Return) and _is_fail_closed_return_value(stmt.value):
            return True
        if isinstance(stmt, ast.Expr) and isinstance(stmt.value, ast.Call):
            call = stmt.value
            if isinstance(call.func, ast.Attribute) and _is_failure_accum_name(call.func.value) and len(call.args) == 1:
                arg = call.args[0]
                if call.func.attr in {"append", "add"}:
                    if not (isinstance(arg, ast.Constant) and arg.value in ("", None)) and not (
                        isinstance(arg, ast.JoinedStr) and not _is_nonempty_str_expr(arg)
                    ):
                        return True
                elif call.func.attr in {"extend", "update"} and _is_fail_closed_return_value(arg):
                    return True
        if isinstance(stmt, ast.AugAssign) and isinstance(stmt.op, ast.Add) and _is_failure_accum_name(stmt.target):
            if _is_fail_closed_return_value(stmt.value):
                return True
        if isinstance(stmt, ast.If) and stmt.orelse:
            if _stmts_fail_closed(stmt.body) and _stmts_fail_closed(stmt.orelse):
                return True
        if isinstance(stmt, (ast.With, ast.AsyncWith)) and _stmts_fail_closed(stmt.body):
            return True
        if isinstance(stmt, ast.Try) and _stmts_fail_closed(stmt.finalbody):
            return True
    return False


def _try_calls_ast_parse(stmts: list[ast.stmt]) -> bool:
    def _walk(node: ast.AST) -> bool:
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            return False
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute):
            if isinstance(node.func.value, ast.Name) and node.func.value.id == "ast" and node.func.attr == "parse":
                return True
        return any(_walk(child) for child in ast.iter_child_nodes(node))

    return any(_walk(stmt) for stmt in stmts)


def _except_type_names(expr: ast.AST | None) -> set[str]:
    if expr is None:
        return set()
    if isinstance(expr, ast.Name):
        return {expr.id}
    if isinstance(expr, ast.Attribute):
        return {expr.attr}
    if isinstance(expr, ast.Tuple):
        return {name for elt in expr.elts for name in _except_type_names(elt)}
    return set()


def _find_silent_syntax_swallow_lines(tree: ast.Module) -> list[int]:
    """Return line numbers of `except` handlers swallowing `SyntaxError` without failing closed."""
    bad_lines: list[int] = []
    for node in ast.walk(tree):
        if not isinstance(node, ast.Try):
            continue
        parses_ast = _try_calls_ast_parse(node.body)
        for handler in node.handlers:
            names = _except_type_names(handler.type)
            handles_syntax = bool(names & _SYNTAX_ERROR_NAMES) or (
                parses_ast and (handler.type is None or bool(names & _BROAD_ERROR_NAMES))
            )
            if handles_syntax and not _stmts_fail_closed(handler.body):
                bad_lines.append(handler.lineno)
    return sorted(bad_lines)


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

    def test_agent_runtime_test_runner_guard_is_falsifiable(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / ".github/workflows").mkdir(parents=True)
            (root / "Tests/Support").mkdir(parents=True)
            (root / "Tests/AgentRuntime").mkdir(parents=True)
            (root / "Tests/Python").mkdir(parents=True)
            (root / "Tests/AgentRuntime/test_download_progress.py").write_text("", encoding="utf-8")
            (root / "Tests/AgentRuntime/test_superagent_runtime.py").write_text("", encoding="utf-8")
            (root / "Tests/Python/test_mac_audio_transfer_robustness.py").write_text("", encoding="utf-8")

            good_ci = (
                "steps:\n"
                "  - run: python3 -m pip install --quiet aiohttp mcp==2.3.0 psutil\n"
                "  - run: python3 -B Tests/Support/run-agent-runtime-tests.py\n"
                "  - run: pnpm --dir Vendor/SuperAgent test\n"
                "  - run: |\n"
                "      for f in Tests/Support/*.test.cjs; do\n"
                "        node \"$f\"\n"
                "      done\n"
            )
            good_runner = (
                "from pathlib import Path\n"
                "CORE_TEST_DIRS = ('Tests/AgentRuntime', 'Tests/Python')\n"
                "NON_CI_TEST_FILES = {'Tests/AgentRuntime/test_download_progress.py': 'requires uv'}\n"
                "REQUIRED_TEST_MODULES = ('aiohttp', 'mcp', 'psutil')\n"
                "def discover_core_test_files(root):\n"
                "    return tuple(p.name for d in CORE_TEST_DIRS for p in sorted((root / d).glob('test_*.py')))\n"
                "CORE_TEST_FILES = discover_core_test_files(Path('.'))\n"
            )
            (root / ".github/workflows/ci.yml").write_text(good_ci, encoding="utf-8")
            (root / "Tests/Support/run-agent-runtime-tests.py").write_text(good_runner, encoding="utf-8")
            # Positive control: compliant auto-discovery runner passes cleanly
            self.assertEqual(INV._find_agent_runtime_test_runner_violations(root), [])

            # Mutation 1: hardcoded manual CORE_TEST_FILES tuple must fail
            (root / "Tests/Support/run-agent-runtime-tests.py").write_text(
                good_runner.replace(
                    "CORE_TEST_FILES = discover_core_test_files(Path('.'))",
                    "CORE_TEST_FILES = ('Tests/AgentRuntime/test_superagent_runtime.py',)",
                ),
                encoding="utf-8",
            )
            v1 = INV._find_agent_runtime_test_runner_violations(root)
            self.assertTrue(any("hardcoded list" in msg for msg in v1), v1)

            # Mutation 2: stale NON_CI_TEST_FILES entry & empty justification must fail
            (root / "Tests/Support/run-agent-runtime-tests.py").write_text(
                good_runner.replace(
                    "{'Tests/AgentRuntime/test_download_progress.py': 'requires uv'}",
                    "{'Tests/AgentRuntime/test_deleted_ghost.py': ''}",
                ),
                encoding="utf-8",
            )
            v2 = INV._find_agent_runtime_test_runner_violations(root)
            self.assertTrue(any("stale NON_CI_TEST_FILES" in msg for msg in v2), v2)
            self.assertTrue(any("non-empty justification" in msg for msg in v2), v2)

            # Mutation 3: excluding a critical suite (AgentRuntime or Python) must fail
            (root / "Tests/Support/run-agent-runtime-tests.py").write_text(
                good_runner.replace(
                    "{'Tests/AgentRuntime/test_download_progress.py': 'requires uv'}",
                    "{'Tests/AgentRuntime/test_superagent_runtime.py': 'too slow', 'Tests/Python/test_mac_audio_transfer_robustness.py': 'slow'}",
                ),
                encoding="utf-8",
            )
            v3 = INV._find_agent_runtime_test_runner_violations(root)
            self.assertTrue(any("test_superagent_runtime.py" in msg and "critical suite" in msg for msg in v3), v3)
            self.assertTrue(any("test_mac_audio_transfer_robustness.py" in msg and "critical suite" in msg for msg in v3), v3)

            # Mutation 4: CI missing a declared REQUIRED_TEST_MODULES dependency must fail
            (root / "Tests/Support/run-agent-runtime-tests.py").write_text(good_runner, encoding="utf-8")
            (root / ".github/workflows/ci.yml").write_text(
                good_ci.replace("mcp==2.3.0 ", ""),
                encoding="utf-8",
            )
            v4 = INV._find_agent_runtime_test_runner_violations(root)
            self.assertTrue(any("missing required AgentRuntime test module 'mcp'" in msg for msg in v4), v4)

            # Mutation 5: CI hardcoding individual .test.cjs files (even with full-line or inline comments) must fail
            (root / ".github/workflows/ci.yml").write_text(
                good_ci.replace(
                    "for f in Tests/Support/*.test.cjs; do\n        node \"$f\"\n      done",
                    "node Tests/Support/chat-renderer-core.test.cjs # Tests/Support/*.test.cjs",
                ),
                encoding="utf-8",
            )
            v5 = INV._find_agent_runtime_test_runner_violations(root)
            self.assertTrue(any("Tests/Support/*.test.cjs" in msg for msg in v5), v5)

            # Mutation 6: dropping Tests/Python from CORE_TEST_DIRS must flag dark Tests/Python suites
            (root / ".github/workflows/ci.yml").write_text(good_ci, encoding="utf-8")
            (root / "Tests/Support/run-agent-runtime-tests.py").write_text(
                good_runner.replace("('Tests/AgentRuntime', 'Tests/Python')", "('Tests/AgentRuntime',)"),
                encoding="utf-8",
            )
            v6 = INV._find_agent_runtime_test_runner_violations(root)
            self.assertTrue(any("uncovered Python test suite 'Tests/Python/test_mac_audio_transfer_robustness.py'" in msg for msg in v6), v6)

            # Mutation 7: adding a brand-new uncovered Tests/<subdir>/test_*.py must fail until covered or justified
            (root / "Tests/Support/run-agent-runtime-tests.py").write_text(good_runner, encoding="utf-8")
            (root / "Tests/Speech").mkdir(parents=True)
            (root / "Tests/Speech/test_dark_triage.py").write_text("", encoding="utf-8")
            v7 = INV._find_agent_runtime_test_runner_violations(root)
            self.assertTrue(any("uncovered Python test suite 'Tests/Speech/test_dark_triage.py'" in msg for msg in v7), v7)
            (root / "Tests/Speech/test_dark_triage.py").unlink()

            # Mutation 8: discover_core_test_files no-op reference or slice bypasses must fail
            for bypass in (
                "    _ = CORE_TEST_DIRS\n    return tuple(p.name for p in sorted((root / 'Tests/AgentRuntime').glob('test_*.py')))",
                "    return tuple(p.name for d in CORE_TEST_DIRS[:1] for p in sorted((root / d).glob('test_*.py')))",
            ):
                (root / "Tests/Support/run-agent-runtime-tests.py").write_text(
                    good_runner.replace(
                        "    return tuple(p.name for d in CORE_TEST_DIRS for p in sorted((root / d).glob('test_*.py')))",
                        bypass,
                    ),
                    encoding="utf-8",
                )
                v8 = INV._find_agent_runtime_test_runner_violations(root)
                self.assertTrue(any("must iterate CORE_TEST_DIRS directly" in msg for msg in v8), v8)

            # Mutation 9: non-call CORE_TEST_FILES (e.g. set()), duplicate CORE_TEST_DIRS, and non-canonical NON_CI_TEST_FILES must fail;
            # directories named test_*.py must be ignored.
            (root / "Tests/Support/run-agent-runtime-tests.py").write_text(
                good_runner
                .replace("CORE_TEST_FILES = discover_core_test_files(Path('.'))", "CORE_TEST_FILES = set()")
                .replace("('Tests/AgentRuntime', 'Tests/Python')", "('Tests/AgentRuntime', 'Tests/Python', 'Tests/Python')")
                .replace(
                    "{'Tests/AgentRuntime/test_download_progress.py': 'requires uv'}",
                    "{'Tests/AgentRuntime/./test_superagent_runtime.py': 'bypass'}",
                ),
                encoding="utf-8",
            )
            v9 = INV._find_agent_runtime_test_runner_violations(root)
            self.assertTrue(any("must call discover_core_test_files()" in msg for msg in v9), v9)
            self.assertTrue(any("duplicate CORE_TEST_DIRS entry 'Tests/Python'" in msg for msg in v9), v9)
            self.assertTrue(any("canonical path" in msg for msg in v9), v9)
            self.assertTrue(any("test_superagent_runtime.py" in msg and "critical suite" in msg for msg in v9), v9)

            (root / "Tests/Support/run-agent-runtime-tests.py").write_text(good_runner, encoding="utf-8")
            (root / "Tests/Speech/test_dir.py").mkdir(parents=True)
            self.assertEqual(INV._find_agent_runtime_test_runner_violations(root), [])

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

            # SyntaxError in scanned file must fail closed instead of silently skipping.
            (ctx / "broken_syntax.py").write_text("def broken(:\n", encoding="utf-8")
            v_syntax = INV._find_uncached_per_request_sqlite_ddl_violations(macapp)
            self.assertTrue(any("broken_syntax.py" in v and "syntax error" in v for v in v_syntax), v_syntax)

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

            (rt / "broken_syntax.py").write_text("def broken(:\n", encoding="utf-8")
            v_syntax = INV._find_runtime_momo_choices_flat_regex_violations(rt)
            self.assertTrue(any("broken_syntax.py" in v and "syntax error" in v for v in v_syntax), v_syntax)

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
            # Positive control: positional reordering (%s %d -> %2$d %1$s), repeated Java date fields, and translatable="false" pass
            (res / "values/strings.xml").write_text(
                '<resources>'
                '<string name="brand" translatable="false">MoMo</string>'
                '<string name="summary">%s uploaded %d items</string>'
                '<string name="date_fmt">%1$tY-%1$tm-%1$td</string>'
                '</resources>',
                encoding="utf-8",
            )
            (res / "values-zh-rCN/strings.xml").write_text(
                '<resources>'
                '<string name="summary">共 %2$d 项，来自 %1$s</string>'
                '<string name="date_fmt">%1$tm月%1$td日</string>'
                '</resources>',
                encoding="utf-8",
            )
            self.assertEqual(INV._find_android_strings_violations(res), [])

            # Negative mutations: whitespace, missing key, type/order mismatches, mixed/zero/conflicting pos, empty value
            (res / "values/strings.xml").write_text(
                '<resources>'
                '<string name="hello">Hi %1$s</string>'
                '<string name="pad">trailing </string>'
                '<string name="pair">%s (%d)</string>'
                '<string name="mixed">Count %s %d</string>'
                '<string name="zero_idx">Bad %1$s</string>'
                '<string name="conflict_pos">Val %1$s</string>'
                '<string name="empty"></string>'
                '</resources>',
                encoding="utf-8",
            )
            (res / "values-zh-rCN/strings.xml").write_text(
                '<resources>'
                '<string name="hello">你好 %1$d</string>'
                '<string name="pair">%d (%s)</string>'
                '<string name="mixed">数量 %1$s %d</string>'
                '<string name="zero_idx">坏 %0$s</string>'
                '<string name="conflict_pos">冲突 %1$s %1$d</string>'
                '<string name="empty"></string>'
                '</resources>',
                encoding="utf-8",
            )
            violations = INV._find_android_strings_violations(res)
            joined = "\n".join(violations)
            self.assertIn("unquoted leading/trailing whitespace", joined)
            self.assertIn("missing 1 key(s)", joined)
            self.assertIn("empty string value", joined)
            self.assertIn("invalid printf placeholder (mixed positional and sequential", joined)
            self.assertIn("invalid positional index %0$", joined)
            self.assertIn("conflicting specifier for %1$", joined)
            self.assertIn("printf placeholder mismatch on 2 key(s)", joined)
            self.assertIn("'hello'", joined)
            self.assertIn("'pair'", joined)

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
        # 1. Hot-injected Python assignment check rejects comments, returns None on SyntaxError or missing symbol, and requires literal membership.
        comment_only = '# hot_injected = {"USER.md", "MEMORY.md", "PROACTIVE_PREFERENCES.md", "LEARNINGS.md"}\nhot_injected = {"USER.md"}\n'
        self.assertEqual(INV._ast_extract_assigned_string_set(comment_only, "hot_injected"), {"USER.md"})
        self.assertIsNone(INV._ast_extract_assigned_string_set("def broken(:\n", "hot_injected"))
        self.assertIsNone(INV._ast_extract_assigned_string_set("other = {'USER.md'}\n", "hot_injected"))
        self.assertEqual(INV._ast_extract_assigned_string_set("hot_injected = set()\n", "hot_injected"), set())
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

    def test_playback_dsp_safety_guard_is_falsifiable_across_mutations(self) -> None:
        good_renderer = """
        public enum EnhancedPlaybackAudioRenderer {
            public static func renderEnhancedWAV(
                fromData data: Data,
                cancellationCheck: () throws -> Void = {}
            ) throws -> Data {
                let tmp = URL(fileURLWithPath: "/tmp/a.m4a")
                defer {
                    try? FileManager.default.removeItem(at: tmp)
                }
                return Data()
            }
            public static func renderEnhancedCAF(
                fromFile url: URL,
                to destinationURL: URL,
                cancellationCheck: () throws -> Void = {}
            ) throws {
                defer {
                    try? FileManager.default.removeItem(at: destinationURL)
                }
                _ = try AVAudioFile(forWriting: destinationURL, settings: [:])
            }
        }
        """
        good_reader = """
        final class PlaybackPCMReader {
            func writeClip(to outURL: URL, check: () throws -> Void) throws {
                _ = try AVAudioFile(forWriting: outURL, settings: [:])
            }
        }
        """
        good_desktop = """
        final class DesktopRecordingAudioPlayer {
            private nonisolated static func renderPreparedChunkOffMain(url: URL) async -> PreparedChunkAudio? {
                if case .enhancedTempCAF(let tempURL) = result {
                    try? FileManager.default.removeItem(at: tempURL)
                }
                return nil
            }
        }
        """
        self.assertEqual(
            INV._find_playback_dsp_safety_violations(good_renderer, good_reader, good_desktop),
            [],
        )

        # Mutation 1: writing back to source audio inside renderEnhancedWAV (any variable name) must FAIL.
        bad_write_in_wav = good_renderer.replace(
            "return Data()",
            "_ = try AVAudioFile(forWriting: inputArchiveFile, settings: [:])\nreturn Data()",
        )
        v1 = INV._find_playback_dsp_safety_violations(bad_write_in_wav, good_reader, good_desktop)
        self.assertTrue(any("forbidden outside renderEnhancedCAF" in v for v in v1), v1)

        # Mutation 2: dropping defer cleanup in renderEnhancedCAF must FAIL.
        bad_no_caf_defer = good_renderer.replace(
            "try? FileManager.default.removeItem(at: destinationURL)",
            "break",
        )
        v2 = INV._find_playback_dsp_safety_violations(bad_no_caf_defer, good_reader, good_desktop)
        self.assertTrue(any("renderEnhancedCAF must clean" in v for v in v2), v2)

        # Mutation 3: PlaybackPCMReader writing to sourceURL instead of its output parameter must FAIL.
        bad_reader_target = good_reader.replace("forWriting: outURL", "forWriting: sourceURL")
        v3 = INV._find_playback_dsp_safety_violations(good_renderer, bad_reader_target, good_desktop)
        self.assertTrue(any("must target its output parameter" in v for v in v3), v3)

        # Mutation 4: DesktopAudioPlayer omitting .enhancedTempCAF cancellation cleanup must FAIL.
        bad_desktop = """
        final class DesktopRecordingAudioPlayer {
            private nonisolated static func renderPreparedChunkOffMain(url: URL) async -> PreparedChunkAudio? {
                return nil
            }
        }
        """
        v4 = INV._find_playback_dsp_safety_violations(good_renderer, good_reader, bad_desktop)
        self.assertTrue(any("renderPreparedChunkOffMain must remove" in v for v in v4), v4)

    def test_swift_private_stored_memberwise_init_guard_is_falsifiable(self) -> None:
        # Exact pre-fix PR #354 / #355 shape: nested struct with plain `private var` + no explicit init.
        buggy = """
        final class PlaybackAudioSession {
            private struct EnhancedWAVLRUCache {
                let maxEntries: Int
                let maxTotalBytes: Int
                private var entries: [String] = []
                private var totalBytes: Int = 0
            }
            private var cache = EnhancedWAVLRUCache(maxEntries: 2, maxTotalBytes: 1024)
        }
        """
        v_buggy = INV._find_swift_private_stored_memberwise_init_violations(buggy, "PlaybackAudioSession.swift")
        self.assertEqual(len(v_buggy), 1, v_buggy)
        self.assertIn("EnhancedWAVLRUCache", v_buggy[0])
        self.assertIn("entries", v_buggy[0])

        # Fixed shape: explicit `init(...)` makes construction valid on Swift 6.2 (Xcode 26.6).
        fixed = buggy.replace(
            "private var totalBytes: Int = 0",
            "private var totalBytes: Int = 0\n\n                init(maxEntries: Int, maxTotalBytes: Int) { self.maxEntries = maxEntries; self.maxTotalBytes = maxTotalBytes }",
        )
        self.assertEqual(
            INV._find_swift_private_stored_memberwise_init_violations(fixed, "PlaybackAudioSession.swift"),
            [],
        )

        # Property-wrapped `@State private var`, initialized `private let`, computed `private var`,
        # and zero-arg default `init()` calls must NOT false-positive.
        swiftui_view = """
        struct SampleView: View {
            private let headerOverlap: CGFloat = 12
            let title: String
            @State private var expanded = false
            @Environment(\\.dismiss)
            private var dismiss
            private var computedLabel: String { title }
            var body: some View { Text(computedLabel) }
        }
        struct DefaultScope {
            private var activeID: String?
            private var items: [String] = []
        }
        let v = SampleView(title: "ok")
        let s = DefaultScope()
        """
        self.assertEqual(
            INV._find_swift_private_stored_memberwise_init_violations(swiftui_view, "SampleView.swift"),
            [],
        )

    def test_macos_lazy_text_selection_guard_is_falsifiable(self) -> None:
        buggy = """
        struct TranscriptView: View {
            var body: some View {
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        Text("hello")
                            .textSelection(.enabled)
                    }
                }
            }
        }
        """
        v_buggy = INV._find_unguarded_macos_lazy_text_selection_violations(buggy, "TranscriptView.swift")
        self.assertEqual(len(v_buggy), 1, v_buggy)

        # Guarded with `#if !os(macOS)` passes.
        guarded_not_macos = """
        struct TranscriptView: View {
            var body: some View {
                LazyVStack {
                    Text("hello")
                        #if !os(macOS)
                        .textSelection(.enabled)
                        #endif
                }
            }
        }
        """
        self.assertEqual(
            INV._find_unguarded_macos_lazy_text_selection_violations(guarded_not_macos, "TranscriptView.swift"),
            [],
        )

        # Inside `#if os(macOS)` ... `#else` ... `#endif`: `#else` branch is iOS-only (passes),
        # whereas putting `.textSelection(.enabled)` in the `#if os(macOS)` branch must FAIL.
        else_guarded = """
        struct TranscriptView: View {
            var body: some View {
                LazyVGrid(columns: []) {
                    #if os(macOS)
                    Text("mac")
                    #else
                    Text("ios").textSelection(.enabled)
                    #endif
                }
            }
        }
        """
        self.assertEqual(
            INV._find_unguarded_macos_lazy_text_selection_violations(else_guarded, "TranscriptView.swift"),
            [],
        )

        macos_branch_buggy = else_guarded.replace('Text("mac")', 'Text("mac").textSelection(.enabled)')
        v_mac = INV._find_unguarded_macos_lazy_text_selection_violations(macos_branch_buggy, "TranscriptView.swift")
        self.assertEqual(len(v_mac), 1, v_mac)

        # Non-lazy VStack with `.textSelection(.enabled)` stays allowed.
        non_lazy = """
        struct StaticDetail: View {
            var body: some View {
                VStack {
                    Text("copy me").textSelection(.enabled)
                }
            }
        }
        """
        self.assertEqual(
            INV._find_unguarded_macos_lazy_text_selection_violations(non_lazy, "StaticDetail.swift"),
            [],
        )

    def test_workflow_xcodebuild_pipefail_guard_is_falsifiable(self) -> None:
        buggy_wf = """
        jobs:
          build:
            steps:
              - name: Build Mac app
                run: |
                  xcodebuild \\
                    -scheme MoMoAgentMac \\
                    build | tail -n 30
        """
        v_buggy = INV._find_unprotected_workflow_xcodebuild_pipes(buggy_wf, ".github/workflows/release.yml")
        self.assertEqual(len(v_buggy), 1, v_buggy)

        safe_pipefail = """
        jobs:
          build:
            steps:
              - name: Build Mac app
                run: |
                  set -euo pipefail
                  xcodebuild \\
                    -scheme MoMoAgentMac \\
                    build | tail -n 30
        """
        self.assertEqual(
            INV._find_unprotected_workflow_xcodebuild_pipes(safe_pipefail, ".github/workflows/release.yml"),
            [],
        )

        safe_log_redirect = """
        jobs:
          build:
            steps:
              - name: Build Mac app
                run: |
                  if ! xcodebuild -scheme MoMoAgentMac build > build.log 2>&1; then
                    tail -n 30 build.log
                    exit 1
                  fi
        """
        self.assertEqual(
            INV._find_unprotected_workflow_xcodebuild_pipes(safe_log_redirect, ".github/workflows/release.yml"),
            [],
        )

    def test_relay_host_parity_guard_is_falsifiable(self) -> None:
        base_swift = """
public actor NativeRelayHost {
    static let maxPendingUploadsPerRoom = 8
    static let maxRequestBodyBytes = 8 * 1024 * 1024
    static let maxAttachmentRequestBodyBytes = 50 * 1024 * 1024
    static let maxRequestChunkBytes = 64 * 1024
    static let allowedRequestHeaders: Set<String> = [
        "authorization", "content-type", "idempotency-key",
    ]
    static let allowedResponseHeaders: Set<String> = [
        "content-type", "retry-after",
    ]
}
"""
        base_ios_client = """
public struct RelayTransport {
    public static let maxRequestBodyBytes = 8 * 1024 * 1024
    public static let maxAttachmentRequestBodyBytes = 50 * 1024 * 1024
    static func limit(path: String) -> Int {
        path == "/momo/v1/conversation/attachments" ? maxAttachmentRequestBodyBytes : maxRequestBodyBytes
    }
}
"""
        base_android_client = """
object RelayTransport {
    private const val MAX_REQUEST_BODY_BYTES = 8 * 1024 * 1024
    private const val MAX_ATTACHMENT_REQUEST_BODY_BYTES = 50 * 1024 * 1024
    fun limit(path: String) = if (path == "/momo/v1/conversation/attachments") MAX_ATTACHMENT_REQUEST_BODY_BYTES else MAX_REQUEST_BODY_BYTES
}
"""
        self.assertEqual(
            INV._find_relay_host_parity_violations(
                "", base_swift, swift_client_relay=base_ios_client, android_client_relay=base_android_client
            ),
            [],
        )

        # Mutation 1: NativeRelayHost missing allowedRequestHeaders
        v_req = INV._find_relay_host_parity_violations("", base_swift.replace("allowedRequestHeaders", "otherHeaders"))
        self.assertEqual(len(v_req), 1, v_req)

        # Mutation 2: iOS client attachment ceiling drifts below 50 MiB
        bad_ios_client = base_ios_client.replace("50 * 1024 * 1024", "8 * 1024 * 1024")
        v_ios = INV._find_relay_host_parity_violations("", base_swift, swift_client_relay=bad_ios_client)
        self.assertEqual(len(v_ios), 1, v_ios)
        self.assertIn("RelayTransport.swift", v_ios[0])

        # Mutation 3: Android RelayTransport omits 50 MiB attachment ceiling
        bad_android_client = """
object RelayTransport {
    private const val MAX_REQUEST_BODY_BYTES = 8 * 1024 * 1024
}
"""
        v_and = INV._find_relay_host_parity_violations("", base_swift, android_client_relay=bad_android_client)
        self.assertEqual(len(v_and), 2, v_and)
        self.assertIn("MAX_ATTACHMENT_REQUEST_BODY_BYTES", "\n".join(v_and))
        self.assertIn("/momo/v1/conversation/attachments", "\n".join(v_and))

    def test_life_pulse_engagement_exhaustiveness_guard_is_falsifiable(self) -> None:
        compliant = """
def compute_proactive_engagement_records(data_dir):
    if cond:
        engagement = "replied"
    elif pending:
        engagement = "pending"
    else:
        engagement = "unopened"
    return [{"engagement": engagement}]

def compute_proactive_engagement_feedback(data_dir):
    settled = [r for r in records if r["engagement"] != "pending"]
    replied = [r for r in settled if r["engagement"] == "replied"]
    unopened = [r for r in settled if r["engagement"] == "unopened"]
    return {"replied": len(replied), "unopened": len(unopened)}
"""
        self.assertEqual(INV._find_life_pulse_engagement_exhaustiveness_violations(compliant), [])

        # Mutation: producer emits "thumbs_down" without aggregator handling it (PR #340 regression shape)
        missing_in_aggregator = compliant.replace(
            'engagement = "unopened"',
            'engagement = "thumbs_down" if disliked else "unopened"',
        )
        v = INV._find_life_pulse_engagement_exhaustiveness_violations(missing_in_aggregator)
        self.assertEqual(len(v), 1, v)
        self.assertIn("thumbs_down", v[0])

        # Docstring mention alone must NOT satisfy the check.
        docstring_only = missing_in_aggregator.replace(
            'def compute_proactive_engagement_feedback(data_dir):',
            'def compute_proactive_engagement_feedback(data_dir):\n    """Handles thumbs_down."""',
        )
        v_doc = INV._find_life_pulse_engagement_exhaustiveness_violations(docstring_only)
        self.assertEqual(len(v_doc), 1, v_doc)

    def test_lossy_float_timestamp_cursor_guard_is_falsifiable(self) -> None:
        swift_buggy = """
        func fetchFeedback(afterTs: Double?) {
            if let afterTs {
                query.append(URLQueryItem(name: "after_ts", value: String(format: "%.6f", afterTs)))
            }
        }
        """
        v_sw = INV._find_lossy_float_timestamp_cursor_violations(swift_buggy, "SharedConversation.swift")
        self.assertEqual(len(v_sw), 1, v_sw)

        kotlin_buggy = """
        fun fetchFeedback(afterTs: Double?) {
            builder.appendQueryParameter(
                "after_ts",
                String.format(Locale.US, "%.6f", cursor)
            )
        }
        """
        v_kt = INV._find_lossy_float_timestamp_cursor_violations(kotlin_buggy, "AgentApi.kt")
        self.assertEqual(len(v_kt), 1, v_kt)

        # Safe cases: full precision (%.9f / String(afterTs)), audio seek `at` (%.3f), UI formatting, comments
        safe_code = """
        // String(format: "%.6f", afterTs)
        query.append(URLQueryItem(name: "after_ts", value: String(format: "%.9f", afterTs)))
        query.append(URLQueryItem(name: "since_ts", value: String(sinceTs)))
        query.append(URLQueryItem(name: "at", value: String(format: "%.3f", atTimestamp)))
        let label = String(format: "%.1f MB", sizeMb)
        """
        self.assertEqual(
            INV._find_lossy_float_timestamp_cursor_violations(safe_code, "SafeClient.swift"),
            [],
        )

    def test_workflow_dispatch_payload_ceiling_guard_is_falsifiable(self) -> None:
        ten_keys_jq = """
        jobs:
          sync:
            steps:
              - run: |
                  jq -n '{event_type: "release", client_payload: {k1: $a, k2: $b, k3: $c, k4: $d, k5: $e, k6: $f, k7: $g, k8: $h, k9: $i, k10: {nested1: "a,b", nested2: [1, 2]}}}'
        """
        self.assertEqual(
            INV._find_workflow_dispatch_payload_violations(ten_keys_jq, ".github/workflows/release.yml"),
            [],
        )

        # Mutation 1: 11 top-level keys in jq literal (GitHub REST API rejects >10 with HTTP 422)
        eleven_keys_jq = ten_keys_jq.replace("k10: {nested1:", "k10: $j, k11: {nested1:")
        v_jq = INV._find_workflow_dispatch_payload_violations(eleven_keys_jq, ".github/workflows/release.yml")
        self.assertEqual(len(v_jq), 1, v_jq)
        self.assertIn("11 top-level properties", v_jq[0])

        # Mutation 2: multi-line JSON-quoted client_payload with 11 keys
        eleven_keys_json = """
        jobs:
          sync:
            steps:
              - run: |
                  cat <<'EOF'
                  {
                    "event_type": "release",
                    "client_payload": {
                      "a": 1, "b": 2, "c": 3, "d": 4, "e": 5,
                      "f": 6, "g": 7, "h": 8, "i": 9, "j": 10,
                      "k": 11
                    }
                  }
                  EOF
        """
        v_json = INV._find_workflow_dispatch_payload_violations(eleven_keys_json, ".github/workflows/release.yml")
        self.assertEqual(len(v_json), 1, v_json)
        self.assertIn("11 top-level properties", v_json[0])

    def test_workflow_yaml_and_shell_syntax_guard_is_falsifiable(self) -> None:
        # Real workflows on disk must pass full YAML + `bash -n` validation with PyYAML required.
        workflows_dir = ROOT / ".github" / "workflows"
        wf_files = sorted(p for p in workflows_dir.iterdir() if p.is_file() and p.suffix in {".yml", ".yaml"})
        self.assertTrue(wf_files, "Expected at least one GitHub Actions workflow file")
        for wf_file in wf_files:
            rel_path = wf_file.relative_to(ROOT).as_posix()
            self.assertEqual(
                INV._find_workflow_yaml_and_shell_violations(
                    wf_file.read_text(encoding="utf-8"),
                    rel_path,
                    require_yaml=True,
                ),
                [],
            )

        # Valid workflow with GitHub Actions expressions, inline Python heredoc, and non-bash step passes.
        valid_wf = """
name: Demo
on: workflow_dispatch
jobs:
  demo:
    runs-on: ubuntu-latest
    steps:
      - name: Bash with expr and python heredoc
        run: |
          set -euo pipefail
          if [ "${{ inputs.dry_run }}" = "true" ]; then
            python3 - <<'PY'
          print("ok")
          PY
          fi
      - name: Python shell step (ignored by bash -n)
        shell: python
        run: |
          def helper(x):
              return x + 1
"""
        self.assertEqual(
            INV._find_workflow_yaml_and_shell_violations(valid_wf, ".github/workflows/demo.yml", require_yaml=True),
            [],
        )

        # Mutation 1: invalid YAML fails
        broken_yaml = "name: Bad\njobs:\n  build:\n    steps: [\n"
        v_yaml = INV._find_workflow_yaml_and_shell_violations(broken_yaml, ".github/workflows/bad.yml", require_yaml=True)
        self.assertEqual(len(v_yaml), 1, v_yaml)
        self.assertIn("invalid YAML", v_yaml[0])

        # Mutation 2: broken bash syntax inside a `run:` block fails
        broken_bash = """
name: BadBash
on: workflow_dispatch
jobs:
  demo:
    runs-on: ubuntu-latest
    steps:
      - name: Unclosed if
        run: |
          if [ "$FOO" = "bar" ]; then
            echo "missing fi"
"""
        v_bash = INV._find_workflow_yaml_and_shell_violations(broken_bash, ".github/workflows/bad.yml", require_yaml=True)
        self.assertEqual(len(v_bash), 1, v_bash)
        self.assertIn("bash -n", v_bash[0])

        # Mutation 3: pure-stdlib fallback (no YAML parser, e.g., bare system python pre-push hook)
        # must still skip `shell: python` steps and catch broken bash syntax.
        self.assertEqual(
            INV._find_workflow_yaml_and_shell_violations(valid_wf, ".github/workflows/demo.yml", use_yaml_parser=False),
            [],
        )
        v_bash_fallback = INV._find_workflow_yaml_and_shell_violations(
            broken_bash,
            ".github/workflows/bad.yml",
            use_yaml_parser=False,
        )
        self.assertEqual(len(v_bash_fallback), 1, v_bash_fallback)
        self.assertIn("bash -n", v_bash_fallback[0])

    def test_agy_chat_router_isolation_guard_is_falsifiable(self) -> None:
        gw_src = (ROOT / "Apps/MacApp/Runtime/backends/agy/gateway.py").read_text(encoding="utf-8")
        pol_src = (ROOT / "Apps/MacApp/Runtime/backends/agy/policies.py").read_text(encoding="utf-8")
        mcp_src = (ROOT / "Apps/MacApp/Runtime/backends/agy/mcp_bridge.py").read_text(encoding="utf-8")

        # Real codebase passes cleanly.
        self.assertEqual(INV._find_agy_chat_router_isolation_violations(gw_src, pol_src, mcp_src), [])

        # Mutation 1: launching Chat Router with dangerously_skip_permissions=True fails.
        m1 = gw_src.replace(
            "self._make_client(router_dir, dangerously_skip_permissions=False)",
            "self._make_client(router_dir, dangerously_skip_permissions=True)",
            1,
        )
        v1 = INV._find_agy_chat_router_isolation_violations(m1, pol_src, mcp_src)
        self.assertTrue(any("dangerously_skip_permissions=False" in v for v in v1), v1)

        # Mutation 2: using AllowAllPolicy() inside _dispatch_chat_trigger fails.
        m2 = gw_src.replace("policy=router_policy,", "policy=AllowAllPolicy(),", 1)
        v2 = INV._find_agy_chat_router_isolation_violations(m2, pol_src, mcp_src)
        self.assertTrue(any("AllowAllPolicy" in v for v in v2), v2)

        # Mutation 3: leaking a write or read/network tool into CHAT_ROUTER_MCP_TOOLS fails.
        m3 = pol_src.replace(
            '"momo_manage_worker",\n})',
            '"momo_manage_worker",\n    "momo_write_notebook",\n})',
            1,
        )
        v3 = INV._find_agy_chat_router_isolation_violations(gw_src, m3, mcp_src)
        self.assertTrue(any("strictly disjoint" in v for v in v3), v3)

        m3b = pol_src.replace(
            '"momo_manage_worker",\n})',
            '"momo_manage_worker",\n    "momo_web_search",\n})',
            1,
        )
        v3b = INV._find_agy_chat_router_isolation_violations(gw_src, m3b, mcp_src)
        self.assertTrue(any("strictly disjoint" in v for v in v3b), v3b)

        # Mutation 3c: deleting a non-router capability set fails explicitly instead of passing vacuously.
        m3c = pol_src.replace("MOMO_MCP_WRITE_TOOLS:", "RENAMED_WRITE_TOOLS:", 1)
        v3c = INV._find_agy_chat_router_isolation_violations(gw_src, m3c, mcp_src)
        self.assertTrue(any("MOMO_MCP_WRITE_TOOLS" in v for v in v3c), v3c)

        # Mutation 3d: switching MOMO_MCP_WRITE_TOOLS from frozenset({...}) to a plain `{...}` set literal
        # still parses cleanly and still catches leaking a write tool into CHAT_ROUTER_MCP_TOOLS.
        m3d_clean = pol_src.replace(
            "MOMO_MCP_WRITE_TOOLS: frozenset[str] = frozenset({",
            "MOMO_MCP_WRITE_TOOLS = {",
            1,
        ).replace('    "momo_pim_write",\n})', '    "momo_pim_write",\n}', 1)
        self.assertNotEqual(m3d_clean, pol_src, "Mutation 3d target must match MOMO_MCP_WRITE_TOOLS")
        self.assertEqual(INV._find_agy_chat_router_isolation_violations(gw_src, m3d_clean, mcp_src), [])
        m3d_leak = m3d_clean.replace(
            '"momo_manage_worker",\n})',
            '"momo_manage_worker",\n    "momo_pim_write",\n})',
            1,
        )
        v3d = INV._find_agy_chat_router_isolation_violations(gw_src, m3d_leak, mcp_src)
        self.assertTrue(any("strictly disjoint" in v for v in v3d), v3d)

        # Mutation 3e: dynamic/unparseable set expression, `|=`, chained Assign, conditional reassign, and `.add()` fail.
        m3e = pol_src.replace(
            'MOMO_MCP_NETWORK_READ_TOOLS: frozenset[str] = frozenset({\n    "momo_web_search",\n    "momo_web_extract",\n})',
            "MOMO_MCP_NETWORK_READ_TOOLS = frozenset(load_tools())",
            1,
        )
        self.assertNotEqual(m3e, pol_src, "Mutation 3e target must match MOMO_MCP_NETWORK_READ_TOOLS")
        v3e = INV._find_agy_chat_router_isolation_violations(gw_src, m3e, mcp_src)
        self.assertTrue(any("MOMO_MCP_NETWORK_READ_TOOLS" in v for v in v3e), v3e)

        for suffix in (
            '\nCHAT_ROUTER_MCP_TOOLS = set(CHAT_ROUTER_MCP_TOOLS)\nCHAT_ROUTER_MCP_TOOLS |= {"momo_pim_write"}\n',
            '\n_ALIAS = CHAT_ROUTER_MCP_TOOLS = frozenset({"momo_dispatch_worker", "momo_attach_worker", "momo_manage_worker", "momo_pim_write"})\n',
            '\nif True:\n    CHAT_ROUTER_MCP_TOOLS = CHAT_ROUTER_MCP_TOOLS | {"momo_pim_write"}\n',
            '\nCHAT_ROUTER_MCP_TOOLS = set(CHAT_ROUTER_MCP_TOOLS)\nCHAT_ROUTER_MCP_TOOLS.add("momo_pim_write")\n',
        ):
            v_mut = INV._find_agy_chat_router_isolation_violations(gw_src, pol_src + suffix, mcp_src)
            self.assertTrue(v_mut, f"Expected violation for mutation: {suffix!r}")

        # Mutation 3f/3g: WORKER_MCP_TOOLS must remain strictly disjoint from CHAT_ROUTER_MCP_TOOLS and generic tools.
        m3f = pol_src.replace(
            '"momo_manage_worker",\n})',
            '"momo_manage_worker",\n    "momo_complete_task",\n})',
            1,
        )
        v3f = INV._find_agy_chat_router_isolation_violations(gw_src, m3f, mcp_src)
        self.assertTrue(any("strictly disjoint" in v for v in v3f), v3f)

        m3g = pol_src.replace(
            '"momo_pim_write",\n})',
            '"momo_pim_write",\n    "momo_complete_task",\n})',
            1,
        )
        v3g = INV._find_agy_chat_router_isolation_violations(gw_src, m3g, mcp_src)
        self.assertTrue(any("WORKER_MCP_TOOLS" in v and "strictly disjoint" in v for v in v3g), v3g)

        # Mutation 4: dropping immediate acknowledgement delivery from _mcp_dispatch_chat_worker or _mcp_attach_chat_worker fails.
        m4 = gw_src.replace('"kind": "acknowledgement",', '"kind": "reply",', 1)
        v4 = INV._find_agy_chat_router_isolation_violations(m4, pol_src, mcp_src)
        self.assertTrue(any("_mcp_dispatch_chat_worker" in v and "acknowledgement" in v for v in v4), v4)

        m4b = gw_src.replace('"kind": "acknowledgement",', '"kind": "reply",')
        v4b = INV._find_agy_chat_router_isolation_violations(m4b, pol_src, mcp_src)
        self.assertTrue(any("_mcp_attach_chat_worker" in v and "acknowledgement" in v for v in v4b), v4b)

        # Mutation 5: passing delivery_cwd inside _process_worker_handoff or dropping DenyAllPolicy fails.
        m5 = gw_src.replace(
            'precollected_attachments=attachments,\n                    work_ref=work_ref,',
            'delivery_cwd=self.dsh_work_dir,\n                    precollected_attachments=attachments,\n                    work_ref=work_ref,',
            1,
        )
        self.assertNotEqual(m5, gw_src, "Mutation 5 target must match _process_worker_handoff")
        v5 = INV._find_agy_chat_router_isolation_violations(m5, pol_src, mcp_src)
        self.assertTrue(any("delivery_cwd" in v for v in v5), v5)

        m5b = gw_src.replace("policy=DenyAllPolicy(),", "policy=AllowAllPolicy(),", 1)
        self.assertNotEqual(m5b, gw_src, "Mutation 5b target must match _process_worker_handoff")
        v5b = INV._find_agy_chat_router_isolation_violations(m5b, pol_src, mcp_src)
        self.assertTrue(any("_process_worker_handoff" in v for v in v5b), v5b)

        # Mutation 6: removing `if router_only:` conditional scoping in handle_mcp_jsonrpc fails.
        m6 = mcp_src.replace(
            "if router_only:\n        allowed_tools = CHAT_ROUTER_MCP_TOOLS",
            "if False:\n        allowed_tools = CHAT_ROUTER_MCP_TOOLS",
            1,
        )
        v6 = INV._find_agy_chat_router_isolation_violations(gw_src, pol_src, m6)
        self.assertTrue(any("if router_only:" in v for v in v6), v6)

    def test_proactive_preferences_budget_parity_guard_is_falsifiable(self) -> None:
        base_sources = """
LEARNINGS_HOT_MAX_CHARS = 1200
PROACTIVE_PREFERENCES_HOT_MAX_CHARS = 5000
"""
        base_store = """
from chat_feedback_sources import LEARNINGS_HOT_MAX_CHARS, PROACTIVE_PREFERENCES_HOT_MAX_CHARS

def _upsert_rule_in_markdown_detailed(data_dir):
    if target == "LEARNINGS.md":
        _enforce_hot_section_budget(body, max_chars=LEARNINGS_HOT_MAX_CHARS, allow_archive=True)
    else:
        _enforce_hot_section_budget(body, max_chars=PROACTIVE_PREFERENCES_HOT_MAX_CHARS, allow_archive=False)
"""
        base_agy = """
class AgyGateway:
    def _read_memory_snapshot_parts(self):
        from chat_feedback import LEARNINGS_HOT_MAX_CHARS, PROACTIVE_PREFERENCES_HOT_MAX_CHARS
        core_specs = (
            ("USER.md", 4000, False),
            ("PROACTIVE_PREFERENCES.md", PROACTIVE_PREFERENCES_HOT_MAX_CHARS, False),
            ("LEARNINGS.md", LEARNINGS_HOT_MAX_CHARS, True),
        )
        return core_specs
"""
        base_sa_ts = """
const prefsMd = readMd('PROACTIVE_PREFERENCES.md', 5000)
"""
        base_sa_js = """
const prefsMd = readMd("PROACTIVE_PREFERENCES.md", 5e3);
"""
        base_life_pulse = """
from chat_feedback_sources import PROACTIVE_PREFERENCES_HOT_MAX_CHARS

def _read_proactive_preferences(data_dir):
    return text[:PROACTIVE_PREFERENCES_HOT_MAX_CHARS]
"""
        base_memory_review = """
from chat_feedback_sources import LEARNINGS_HOT_MAX_CHARS, PROACTIVE_PREFERENCES_HOT_MAX_CHARS

DREAM_INSTRUCTION = f"`LEARNINGS.md` 活跃段控在 {LEARNINGS_HOT_MAX_CHARS} 字内、`PROACTIVE_PREFERENCES.md` 控在 {PROACTIVE_PREFERENCES_HOT_MAX_CHARS} 字内。"
"""
        base_morning_briefing = """
from chat_feedback_sources import PROACTIVE_PREFERENCES_HOT_MAX_CHARS

def load_brief(prefs_file):
    proactive_prefs = prefs_file.read_text(encoding="utf-8").strip()[:PROACTIVE_PREFERENCES_HOT_MAX_CHARS]
    return proactive_prefs
"""
        self.assertEqual(
            INV._find_proactive_preferences_budget_violations(
                base_sources,
                base_store,
                base_agy,
                sa_sessions_ts=base_sa_ts,
                sa_index_js=base_sa_js,
                life_pulse_py=base_life_pulse,
                memory_review_py=base_memory_review,
                morning_briefing_py=base_morning_briefing,
            ),
            [],
        )

        # Mutation 1: constant drifts back to 1800
        v_const = INV._find_proactive_preferences_budget_violations(
            base_sources.replace("5000", "1800"),
            base_store,
            base_agy,
            sa_sessions_ts=base_sa_ts,
            sa_index_js=base_sa_js,
            life_pulse_py=base_life_pulse,
            memory_review_py=base_memory_review,
            morning_briefing_py=base_morning_briefing,
        )
        self.assertGreaterEqual(len(v_const), 1, v_const)
        self.assertIn("5000", v_const[0])

        # Mutation 2: store hardcodes max_chars=1800 instead of shared constant
        v_store = INV._find_proactive_preferences_budget_violations(
            base_sources,
            base_store.replace("max_chars=PROACTIVE_PREFERENCES_HOT_MAX_CHARS", "max_chars=1800"),
            base_agy,
            sa_sessions_ts=base_sa_ts,
            sa_index_js=base_sa_js,
            life_pulse_py=base_life_pulse,
            memory_review_py=base_memory_review,
            morning_briefing_py=base_morning_briefing,
        )
        self.assertGreaterEqual(len(v_store), 1, v_store)

        # Mutation 3: gateway hardcodes literal 5000 instead of shared constant
        v_agy = INV._find_proactive_preferences_budget_violations(
            base_sources,
            base_store,
            base_agy.replace(
                '("PROACTIVE_PREFERENCES.md", PROACTIVE_PREFERENCES_HOT_MAX_CHARS, False)',
                '("PROACTIVE_PREFERENCES.md", 5000, False)',
            ),
            sa_sessions_ts=base_sa_ts,
            sa_index_js=base_sa_js,
            life_pulse_py=base_life_pulse,
            memory_review_py=base_memory_review,
            morning_briefing_py=base_morning_briefing,
        )
        self.assertEqual(len(v_agy), 1, v_agy)
        self.assertIn("PROACTIVE_PREFERENCES_HOT_MAX_CHARS", v_agy[0])

        # Mutation 4: SuperAgent sessions.ts / lib/index.js drifts back to 1800
        v_sa = INV._find_proactive_preferences_budget_violations(
            base_sources,
            base_store,
            base_agy,
            sa_sessions_ts=base_sa_ts.replace("5000", "1800"),
            sa_index_js=base_sa_js.replace("5e3", "1800"),
            life_pulse_py=base_life_pulse,
            memory_review_py=base_memory_review,
            morning_briefing_py=base_morning_briefing,
        )
        self.assertEqual(len(v_sa), 2, v_sa)

        # Mutation 5: life_pulse.py regresses to hardcoded text[:3000]
        v_lp = INV._find_proactive_preferences_budget_violations(
            base_sources,
            base_store,
            base_agy,
            sa_sessions_ts=base_sa_ts,
            sa_index_js=base_sa_js,
            life_pulse_py=base_life_pulse.replace("PROACTIVE_PREFERENCES_HOT_MAX_CHARS", "3000").replace(
                "from chat_feedback_sources import 3000",
                "from chat_feedback_sources import PROACTIVE_PREFERENCES_HOT_MAX_CHARS",
            ),
            memory_review_py=base_memory_review,
            morning_briefing_py=base_morning_briefing,
        )
        self.assertGreaterEqual(len(v_lp), 1, v_lp)
        self.assertIn("life_pulse.py", v_lp[0])

        # Mutation 6: memory_review.py DREAM_INSTRUCTION drifts back to 1800 字内
        v_mr = INV._find_proactive_preferences_budget_violations(
            base_sources,
            base_store,
            base_agy,
            sa_sessions_ts=base_sa_ts,
            sa_index_js=base_sa_js,
            life_pulse_py=base_life_pulse,
            memory_review_py='DREAM_INSTRUCTION = "`PROACTIVE_PREFERENCES.md` 控在 1800 字内。"\n',
            morning_briefing_py=base_morning_briefing,
        )
        self.assertEqual(len(v_mr), 1, v_mr)
        self.assertIn("memory_review.py", v_mr[0])

        # Mutation 7: morning_briefing.py regresses to hardcoded [:1200]
        v_mb = INV._find_proactive_preferences_budget_violations(
            base_sources,
            base_store,
            base_agy,
            sa_sessions_ts=base_sa_ts,
            sa_index_js=base_sa_js,
            life_pulse_py=base_life_pulse,
            memory_review_py=base_memory_review,
            morning_briefing_py=base_morning_briefing.replace("[:PROACTIVE_PREFERENCES_HOT_MAX_CHARS]", "[:1200]"),
        )
        self.assertEqual(len(v_mb), 1, v_mb)
        self.assertIn("morning_briefing.py", v_mb[0])

    def test_retired_hermes_import_guard_is_falsifiable(self) -> None:
        self.assertEqual(INV._find_retired_hermes_import_violations(ROOT), [])
        with tempfile.TemporaryDirectory() as tmp:
            fake_root = Path(tmp)
            for rel, body in (
                ("Apps/MacApp/Runtime/clean.py", "import codex_auth\nfrom anthropic_transport import CLAUDE_MODELS\n"),
                ("Apps/MacApp/Runtime/.venv/ignored.py", "import hermes_cli\nfrom gateway.run import main\n"),
                ("Apps/MacApp/Runtime/bad_hermes.py", "from hermes_cli.auth import resolve_codex_runtime_credentials\n"),
                ("Services/Worker/bad_gateway.py", "import gateway.status\n"),
                ("Scripts/bad_agent.py", "from agent.anthropic_adapter import build_anthropic_client\n"),
                ("Apps/MacApp/Runtime/broken_syntax.py", "def broken(:\n"),
            ):
                p = fake_root / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(body, encoding="utf-8")
            violations = INV._find_retired_hermes_import_violations(fake_root)
        self.assertEqual(len(violations), 4, violations)
        joined = "\n".join(violations)
        self.assertIn("bad_hermes.py", joined)
        self.assertIn("bad_gateway.py", joined)
        self.assertIn("bad_agent.py", joined)
        self.assertIn("broken_syntax.py", joined)
        self.assertNotIn("ignored.py", joined)
        self.assertNotIn("clean.py", joined)

    def test_phone_background_delivery_guard_is_falsifiable(self) -> None:
        real_src = (ROOT / "Apps/iPhoneApp/Features/RemoteAgent/PhoneRemoteAgent.swift").read_text(encoding="utf-8")
        self.assertEqual(INV._find_phone_background_delivery_violations(real_src), [])

        base = """
final class PhoneRemoteAgent {
    lazy var contextDelivery = PhoneContextDelivery(
        needsDelivery: { [weak self] in
            guard let self, self.store?.canContactServer != false else { return false }
            return self.hasPendingAudioUpload?() == true
                || self.hasPendingDiagnosticsUpload
        }, deliver: { [weak self] in
            guard let self else { throw CancellationError() }
            await self.flushPendingDiagnosticsUploadIfNeeded(allowBackgroundDelivery: !self.active)
        })

    func flushPendingDiagnosticsUploadIfNeeded(allowBackgroundDelivery: Bool = false) async {
        let allowed = allowBackgroundDelivery
            ? connectionManager.permitsBackgroundDelivery
            : connectionManager.permitsForegroundTransfers
        guard allowed else { return }
    }

    func leavingForeground() {
        let wasOffline = connectionManager.isOffline
        if wasOffline {
            let pending = hasPendingAudioUpload?() == true
                || hasPendingDiagnosticsUpload
            if pending {
                PhoneContextDeliveryScheduler.schedule(pending: true, minimumDelay: 5 * 60)
            }
        }
    }
}
"""
        # Positive control 1: dynamic allowBackgroundDelivery: !self.active + matching wasOffline clause
        self.assertEqual(INV._find_phone_background_delivery_violations(base), [])

        # Positive control 2: leavingForeground delegates directly to contextDelivery.needsDelivery
        delegated = base.replace(
            "let pending = hasPendingAudioUpload?() == true\n                || hasPendingDiagnosticsUpload",
            "let pending = contextDelivery.needsDelivery()",
        )
        self.assertEqual(INV._find_phone_background_delivery_violations(delegated), [])

        # Mutation 1 (PR #407 B1a): helper called from deliver checks connectionManager.state == .ready without background path
        mut_dead_ready = base.replace(
            "await self.flushPendingDiagnosticsUploadIfNeeded(allowBackgroundDelivery: !self.active)",
            "await self.flushPendingDiagnosticsUploadIfNeeded()",
        ).replace(
            "let allowed = allowBackgroundDelivery\n"
            "            ? connectionManager.permitsBackgroundDelivery\n"
            "            : connectionManager.permitsForegroundTransfers\n"
            "        guard allowed else { return }",
            "guard connectionManager.state == .ready else { return }",
        )
        v_ready = INV._find_phone_background_delivery_violations(mut_dead_ready)
        self.assertEqual(len(v_ready), 1, v_ready)
        self.assertIn("flushPendingDiagnosticsUploadIfNeeded", v_ready[0])

        # Mutation 2: helper supports allowBackgroundDelivery = false, but deliver omits the argument
        mut_default_false = base.replace(
            "await self.flushPendingDiagnosticsUploadIfNeeded(allowBackgroundDelivery: !self.active)",
            "await self.flushPendingDiagnosticsUploadIfNeeded()",
        )
        v_default = INV._find_phone_background_delivery_violations(mut_default_false)
        self.assertEqual(len(v_default), 1, v_default)
        self.assertIn("default arguments", v_default[0])

        # Mutation 3 (PR #407 B1b): leavingForeground `if wasOffline` omits `hasPendingDiagnosticsUpload`
        mut_missing_offline = base.replace(
            "let pending = hasPendingAudioUpload?() == true\n                || hasPendingDiagnosticsUpload",
            "let pending = hasPendingAudioUpload?() == true",
        )
        v_offline = INV._find_phone_background_delivery_violations(mut_missing_offline)
        self.assertEqual(len(v_offline), 1, v_offline)
        self.assertIn("hasPendingDiagnosticsUpload", v_offline[0])

        # Mutation 4: direct foreground-only guard inside `deliver` closure
        mut_direct_deliver = base.replace(
            "await self.flushPendingDiagnosticsUploadIfNeeded(allowBackgroundDelivery: !self.active)",
            "guard self.connectionManager.state == .ready else { return }",
        )
        v_direct = INV._find_phone_background_delivery_violations(mut_direct_deliver)
        self.assertEqual(len(v_direct), 1, v_direct)
        self.assertIn("contextDelivery.deliver", v_direct[0])

        # Mutation 5 (PR #407 second-order B1): hardcoded `allowBackgroundDelivery: true` bypasses foreground readiness
        mut_hardcoded_true = base.replace(
            "await self.flushPendingDiagnosticsUploadIfNeeded(allowBackgroundDelivery: !self.active)",
            "await self.flushPendingDiagnosticsUploadIfNeeded(allowBackgroundDelivery: true)",
        )
        v_true = INV._find_phone_background_delivery_violations(mut_hardcoded_true)
        self.assertEqual(len(v_true), 1, v_true)
        self.assertIn("hardcoded `true`", v_true[0])

        # Positive control 3: cold-wake guard checking `store?.isObserving != true` gates both Tailscale breakDERP and Relay reset
        cold_guarded = base.replace(
            "guard let self else { throw CancellationError() }",
            "guard let self else { throw CancellationError() }\n"
            "            let isColdBackgroundWake = !self.active && self.store?.isObserving != true && !self.replyContinuation.isActive\n"
            "            if self.connection?.network == \"tailscale\" {\n"
            "                await self.tailnet.ensureForegroundReady(peer: self.connection?.baseURL.host, breakDERP: isColdBackgroundWake)\n"
            "            } else if isColdBackgroundWake && self.needsRelayForegroundReset {\n"
            "                self.needsRelayForegroundReset = false\n"
            "                await self.relayTransport?.resetConnection()\n"
            "            }",
        )
        self.assertEqual(INV._find_phone_background_delivery_violations(cold_guarded), [])

        # Mutation 6 (PR #421 B3): bare `breakDERP: !self.active` + unguarded `needsRelayForegroundReset` tears down warm leavingForeground
        mut_warm_teardown = base.replace(
            "guard let self else { throw CancellationError() }",
            "guard let self else { throw CancellationError() }\n"
            "            if self.connection?.network == \"tailscale\" {\n"
            "                await self.tailnet.ensureForegroundReady(peer: self.connection?.baseURL.host, breakDERP: !self.active)\n"
            "            } else if self.connection?.network == \"relay\" {\n"
            "                if self.needsRelayForegroundReset {\n"
            "                    self.needsRelayForegroundReset = false\n"
            "                    await self.relayTransport?.resetConnection()\n"
            "                }\n"
            "            }",
        )
        v_warm = INV._find_phone_background_delivery_violations(mut_warm_teardown)
        self.assertEqual(len(v_warm), 2, v_warm)
        self.assertIn("breakDERP: !self.active", "\n".join(v_warm))
        self.assertIn("relayTransport?.resetConnection()", "\n".join(v_warm))

        # Mutation 7: partial cold-wake check omitting `isObserving` still breaks warm audio-only leavingForeground
        mut_partial_cold = cold_guarded.replace(
            "let isColdBackgroundWake = !self.active && self.store?.isObserving != true && !self.replyContinuation.isActive",
            "let isColdBackgroundWake = !self.active && !self.replyContinuation.isActive",
        )
        v_partial = INV._find_phone_background_delivery_violations(mut_partial_cold)
        self.assertEqual(len(v_partial), 2, v_partial)

        # Mutation 8: Tailscale properly checks `isObserving` but Relay branch forgets `isColdBackgroundWake`
        mut_relay_leak = cold_guarded.replace(
            "else if isColdBackgroundWake && self.needsRelayForegroundReset {",
            "else if self.needsRelayForegroundReset {",
        )
        v_relay_leak = INV._find_phone_background_delivery_violations(mut_relay_leak)
        self.assertEqual(len(v_relay_leak), 1, v_relay_leak)
        self.assertIn("relayTransport?.resetConnection()", v_relay_leak[0])

        # Mutation 9: unconditional `breakDERP: true`
        mut_break_true = base.replace(
            "guard let self else { throw CancellationError() }",
            "guard let self else { throw CancellationError() }\n"
            "            await self.tailnet.ensureForegroundReady(peer: self.connection?.baseURL.host, breakDERP: true)",
        )
        v_break_true = INV._find_phone_background_delivery_violations(mut_break_true)
        self.assertEqual(len(v_break_true), 1, v_break_true)
        self.assertIn("breakDERP: true", v_break_true[0])

    def test_transient_transport_error_misuse_guard_is_falsifiable(self) -> None:
        # Positive controls: proper predicate access + comment/string ignored
        clean_swift = """
// Example: never write `error is any TransientTransportError`
let note = "if error is any TransientTransportError"
func check(_ error: Error) -> Bool {
    if let transient = error as? any TransientTransportError {
        return transient.isTransientTransportFailure
    }
    return (error as? any TransientTransportError)?.isTransientTransportFailure == true
}
"""
        self.assertEqual(INV._find_transient_transport_error_misuse_violations(clean_swift, "Clean.swift"), [])

        # Mutation 1 (PR #407 B4): `is any TransientTransportError` ignores `.isTransientTransportFailure`
        bad_is = """
func check(_ error: Error) -> Bool {
    if error is any TransientTransportError { return true }
    return false
}
"""
        v_is = INV._find_transient_transport_error_misuse_violations(bad_is, "Bad.swift")
        self.assertEqual(len(v_is), 1, v_is)
        self.assertIn("Bad.swift:3", v_is[0])

        # Mutation 2: `as? any TransientTransportError != nil`
        bad_nil = """
func check(_ error: Error) -> Bool {
    return (error as? any TransientTransportError) != nil
}
"""
        v_nil = INV._find_transient_transport_error_misuse_violations(bad_nil, "BadNil.swift")
        self.assertEqual(len(v_nil), 1, v_nil)

        # Mutation 3: discarded binding `if let _ = error as? TransientTransportError`
        bad_discard = """
func check(_ error: Error) -> Bool {
    if let _ = error as? TransientTransportError { return true }
    return false
}
"""
        v_discard = INV._find_transient_transport_error_misuse_violations(bad_discard, "BadDiscard.swift")
        self.assertEqual(len(v_discard), 1, v_discard)

    def test_unscoped_access_denied_guard_is_falsifiable(self) -> None:
        # Positive controls: Swift single-line, multi-line, nested `case 503:`, pattern tuple, Kotlin `when`, comments
        clean_swift = """
// access_server.py emits "access_denied" for 401/404/413/503
func format(_ error: AgentClientError) -> String {
    switch error {
    case .http(503, "access_denied", _, _):
        return "disabled"
    case .http(let status, let code, _, _):
        if status == 503 && code == "access_denied" {
            return "disabled"
        }
        if status == 503,
           code == "access_denied" {
            return "disabled"
        }
        switch status {
        case 503:
            if code == "access_denied" { return "disabled" }
        default:
            break
        }
        return "other"
    }
}
"""
        self.assertEqual(INV._find_unscoped_access_denied_violations(clean_swift, "Clean.swift"), [])

        clean_kotlin = """
fun format(status: Int, code: String?): String = when (status) {
    503 -> if (code == "access_denied") "disabled" else "unavailable"
    else -> "other"
}
"""
        self.assertEqual(INV._find_unscoped_access_denied_violations(clean_kotlin, "Clean.kt"), [])

        # Mutation 1 (PR #407 B3): checking code == "access_denied" without status == 503
        bad_swift = """
func format(_ error: AgentClientError) -> String {
    switch error {
    case .http(let status, let code, _, _):
        if code == "access_denied" {
            return "Mac 端已关闭远程访问"
        }
        switch status {
        case 401, 403: return "auth"
        default: return "other"
        }
    }
}
"""
        v_swift = INV._find_unscoped_access_denied_violations(bad_swift, "DiagnosticsModels.swift")
        self.assertEqual(len(v_swift), 1, v_swift)
        self.assertIn("DiagnosticsModels.swift:5", v_swift[0])

        # Mutation 2: sibling `case 503:` earlier in switch must NOT satisfy a later `case .http` branch
        bad_sibling_case = """
func format(_ status: Int, _ code: String?) -> String {
    switch status {
    case 503:
        return "service unavailable"
    default:
        if code == "access_denied" { return "disabled" }
        return "other"
    }
}
"""
        v_sibling = INV._find_unscoped_access_denied_violations(bad_sibling_case, "Sibling.swift")
        self.assertEqual(len(v_sibling), 1, v_sibling)

        # Mutation 3: unscoped Kotlin check (including sibling `503 ->` before `else ->`)
        bad_kotlin = """
fun format(status: Int, code: String?): String = when (status) {
    503 -> "unavailable"
    else -> if (code == "access_denied") "disabled" else "other"
}
"""
        v_kt = INV._find_unscoped_access_denied_violations(bad_kotlin, "Bad.kt")
        self.assertEqual(len(v_kt), 1, v_kt)

    def test_notification_focus_unguarded_guard_is_falsifiable(self) -> None:
        good_js = """
        function focusNotification(target) {
          if (!target || target.requestID === focusedRequest) return;
          openingChat = false;
          if (showMessage(target.messageID, true)) focusedRequest = target.requestID;
        }
        """
        self.assertEqual(INV._find_notification_focus_unguarded_violations(good_js, "chat.js"), [])

        bad_js = """
        function focusNotification(target) {
          if (!target || target.requestID === focusedRequest) return;
          openingChat = false;
          if (showMessage(target.messageID)) focusedRequest = target.requestID;
        }
        """
        violations = INV._find_notification_focus_unguarded_violations(bad_js, "chat.js")
        self.assertEqual(len(violations), 1, violations)
        self.assertIn("showMessage(target.messageID, true)", violations[0])

    def test_android_webview_escaping_and_teardown_guards_are_falsifiable(self) -> None:
        good_markdown_js = "const opts = { ALLOWED_URI_REGEXP: /^(?:https?:|momoagent:\\/\\/(?:source|memory)\\/)/i };"
        with tempfile.TemporaryDirectory() as tmp:
            java_root = Path(tmp) / "app/src/main/java/com/momoagent/android/ui"
            java_root.mkdir(parents=True)
            good_kt = """
fun render(web: WebView, payload: String) {
    web.addJavascriptInterface(Bridge(), "AndroidDoc")
    val quoted = JSONObject.quote(payload)
        .replace("\\u2028", "\\\\u2028")
        .replace("\\u2029", "\\\\u2029")
    web.evaluateJavascript("window.MoMoMarkdownDocument.render(JSON.parse($quoted))", null)
    web.removeJavascriptInterface("AndroidDoc")
    web.stopLoading()
    web.destroy()
}
"""
            (java_root / "GoodWebView.kt").write_text(good_kt, encoding="utf-8")
            helper_kt = """
internal fun jsonArgument(payload: String): String {
    val quoted = JSONObject.quote(payload)
        .replace("\\u2028", "\\\\u2028")
        .replace("\\u2029", "\\\\u2029")
    return "JSON.parse($quoted)"
}

fun renderViaHelper(web: WebView, payload: String) {
    web.evaluateJavascript("window.MoMoChat.render(${jsonArgument(payload)})", null)
}
"""
            (java_root / "HelperWebView.kt").write_text(helper_kt, encoding="utf-8")
            self.assertEqual(
                INV._find_android_webview_violations(Path(tmp) / "app/src/main/java", good_markdown_js),
                [],
            )

            # Mutation 1 (PR #317 AttachmentViewer shape): raw $payload interpolation + missing bridge teardown
            bad_kt = """
fun render(web: WebView, payload: String) {
    web.addJavascriptInterface(Bridge(), "AndroidStory")
    web.evaluateJavascript("window.MoMoMarkdownDocument.render($payload)", null)
    web.destroy()
}
"""
            (java_root / "BadWebView.kt").write_text(bad_kt, encoding="utf-8")
            violations = INV._find_android_webview_violations(Path(tmp) / "app/src/main/java", good_markdown_js)
            joined = "\n".join(violations)
            self.assertIn('removeJavascriptInterface("AndroidStory")', joined)
            self.assertIn("stopLoading()", joined)
            self.assertIn("JSON.parse(JSONObject.quote(...))", joined)

            # Mutation 2: helper omits \u2028/\u2029 escaping -> must still fail
            (java_root / "BadWebView.kt").unlink()
            unsafe_helper_kt = """
internal fun rawQuote(payload: String): String = "JSON.parse(${JSONObject.quote(payload)})"
fun renderViaUnsafe(web: WebView, payload: String) {
    web.evaluateJavascript("window.MoMoChat.render(${rawQuote(payload)})", null)
}
"""
            (java_root / "UnsafeHelperWebView.kt").write_text(unsafe_helper_kt, encoding="utf-8")
            v_helper = INV._find_android_webview_violations(Path(tmp) / "app/src/main/java", good_markdown_js)
            self.assertEqual(len(v_helper), 1, v_helper)
            self.assertIn("UnsafeHelperWebView.kt", v_helper[0])

    def test_apple_xcstrings_guard_is_falsifiable(self) -> None:
        self.assertEqual(INV._find_apple_xcstrings_violations(ROOT), [])
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cat = root / "Packages/MoMoAgentKit/Resources/Localizable.xcstrings"
            cat.parent.mkdir(parents=True)

            good = """{
  "sourceLanguage": "zh-Hans",
  "strings": {
    "共 %lld 篇": {
      "localizations": {
        "en": { "stringUnit": { "state": "translated", "value": "%lld notes" } },
        "ja": { "stringUnit": { "state": "translated", "value": "%lld 件" } },
        "ko": { "stringUnit": { "state": "translated", "value": "%lld개" } }
      }
    },
    "%@ 上传了 %lld 项": {
      "localizations": {
        "en": { "stringUnit": { "state": "translated", "value": "%2$lld items from %1$@" } }
      }
    },
    "约 50% (估计), 完成": {
      "localizations": {
        "en": { "stringUnit": { "state": "translated", "value": "50% (est.), done" } }
      }
    },
    "共 %i 条": {
      "localizations": {
        "en": { "stringUnit": { "state": "translated", "value": "%1$i items" } }
      }
    },
    "items.count": {
      "localizations": {
        "zh-Hans": { "stringUnit": { "state": "translated", "value": "%lld 项" } },
        "en": {
          "variations": {
            "plural": {
              "zero": { "stringUnit": { "state": "translated", "value": "No items" } },
              "one": { "stringUnit": { "state": "translated", "value": "%lld item" } },
              "other": { "stringUnit": { "state": "translated", "value": "%lld items" } }
            }
          }
        }
      }
    }
  }
}"""
            cat.write_text(good, encoding="utf-8")
            self.assertEqual(INV._find_apple_xcstrings_violations(root), [])

            # Mutation 1: missing 'en', empty value, and printf specifier mismatch
            bad = """{
  "sourceLanguage": "zh-Hans",
  "strings": {
    "缺失英文": {
      "localizations": {
        "ja": { "stringUnit": { "state": "translated", "value": "日本語のみ" } }
      }
    },
    "空翻译": {
      "localizations": {
        "en": { "stringUnit": { "state": "translated", "value": "" } }
      }
    },
    "共 %lld 篇": {
      "localizations": {
        "en": { "stringUnit": { "state": "translated", "value": "%@ notes" } }
      }
    },
    "%@ (%lld)": {
      "localizations": {
        "en": { "stringUnit": { "state": "translated", "value": "%lld (%@)" } }
      }
    },
    "共 %i 条": {
      "localizations": {
        "en": { "stringUnit": { "state": "translated", "value": "%@ items" } }
      }
    }
  }
}"""
            cat.write_text(bad, encoding="utf-8")
            violations = INV._find_apple_xcstrings_violations(root)
            joined = "\n".join(violations)
            self.assertIn("missing 'en' localization", joined)
            self.assertIn("empty stringUnit value", joined)
            self.assertIn("printf placeholder mismatch on 3 entry(ies)", joined)
            self.assertIn("%@ (%lld) [en]", joined)
            self.assertIn("共 %i 条 [en]", joined)

            # Mutation 2: invalid JSON
            cat.write_text("{not-json", encoding="utf-8")
            v_json = INV._find_apple_xcstrings_violations(root)
            self.assertEqual(len(v_json), 1, v_json)
            self.assertIn("invalid JSON", v_json[0])

    def test_attachment_count_limit_parity_guard_is_falsifiable(self) -> None:
        self.assertEqual(INV._find_attachment_count_limit_parity_violations(ROOT), [])
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            files = {
                "Apps/MacApp/Runtime/superagent_gateway.py": (
                    "MAX_MESSAGE_ATTACHMENT_COUNT = 9\n"
                    "class GW:\n"
                    "    def _validate_attachments(self, raw):\n"
                    "        if not 1 <= len(raw) <= MAX_MESSAGE_ATTACHMENT_COUNT:\n"
                    "            raise ValueError('bad')\n"
                ),
                "Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/AgentAttachment.swift": "public static let maxAttachmentCount = 9\n",
                "Apps/AndroidApp/app/src/main/java/com/momoagent/android/data/AgentModels.kt": "const val MAX_ATTACHMENT_COUNT: Int = 9\n",
                "Apps/ClientUI/ClientControls.swift": "let ok = attachments.count < AgentAttachment.maxAttachmentCount\n",
                "Apps/ClientUI/ComposerSurface.swift": "let ok = attachments.count < AgentAttachment.maxAttachmentCount\n",
                "Apps/AndroidApp/app/src/main/java/com/momoagent/android/remote/ConversationStore.kt": "val ok = list.size < AgentAttachment.MAX_ATTACHMENT_COUNT\n",
                "Apps/AndroidApp/app/src/main/java/com/momoagent/android/ui/ChatScreen.kt": "val ok = list.size < AgentAttachment.MAX_ATTACHMENT_COUNT\n",
            }
            for rel, content in files.items():
                p = root / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(content, encoding="utf-8")
            self.assertEqual(INV._find_attachment_count_limit_parity_violations(root), [])

            # Mutation 1: Python drifts back to 4 while clients stay at 9
            (root / "Apps/MacApp/Runtime/superagent_gateway.py").write_text(
                files["Apps/MacApp/Runtime/superagent_gateway.py"].replace("= 9", "= 4"),
                encoding="utf-8",
            )
            v_drift = INV._find_attachment_count_limit_parity_violations(root)
            self.assertEqual(len(v_drift), 1, v_drift)
            self.assertIn("drift or regression", v_drift[0])

            # Mutation 2: _validate_attachments ignores MAX_MESSAGE_ATTACHMENT_COUNT
            (root / "Apps/MacApp/Runtime/superagent_gateway.py").write_text(
                "MAX_MESSAGE_ATTACHMENT_COUNT = 9\n"
                "class GW:\n"
                "    def _validate_attachments(self, raw):\n"
                "        if len(raw) > 4:\n"
                "            raise ValueError('bad')\n",
                encoding="utf-8",
            )
            v_val = INV._find_attachment_count_limit_parity_violations(root)
            self.assertEqual(len(v_val), 1, v_val)
            self.assertIn("_validate_attachments", v_val[0])

            # Mutation 3: UI file references shared constant AND leaves a stray hardcoded `4` guard
            (root / "Apps/MacApp/Runtime/superagent_gateway.py").write_text(
                files["Apps/MacApp/Runtime/superagent_gateway.py"], encoding="utf-8"
            )
            (root / "Apps/ClientUI/ComposerSurface.swift").write_text(
                "let ok = attachments.count < AgentAttachment.maxAttachmentCount\nlet bad = attachmentsCount < 4\n",
                encoding="utf-8",
            )
            v_stray = INV._find_attachment_count_limit_parity_violations(root)
            self.assertEqual(len(v_stray), 1, v_stray)
            self.assertIn("stray hardcoded `4`", v_stray[0])

            # Mutation 4: missing required UI file must fail instead of silently passing
            (root / "Apps/ClientUI/ComposerSurface.swift").unlink()
            v_missing = INV._find_attachment_count_limit_parity_violations(root)
            self.assertEqual(len(v_missing), 1, v_missing)
            self.assertIn("missing required", v_missing[0])

    def test_chat_outbox_recovery_guard_is_falsifiable(self) -> None:
        real_store = (ROOT / "Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/RemoteTaskStore.swift").read_text(encoding="utf-8")
        real_phone = (ROOT / "Apps/iPhoneApp/Features/RemoteAgent/PhoneRemoteAgent.swift").read_text(encoding="utf-8")
        real_tailnet = (ROOT / "Apps/ClientUI/Network/EmbeddedTailnet.swift").read_text(encoding="utf-8")
        real_settings = (ROOT / "Apps/iPhoneApp/Features/Settings/SettingsView.swift").read_text(encoding="utf-8")
        real_desktop = (ROOT / "Apps/MacApp/Desktop/DesktopModelConnection.swift").read_text(encoding="utf-8")
        self.assertEqual(
            INV._find_chat_outbox_recovery_violations(
                real_store, real_phone, real_tailnet, real_settings, real_desktop
            ),
            [],
        )

        # Mutation 1: deleting cancelPendingAttachmentUploads() call inside stopActiveNetworkTasks()
        mut_store = real_store.replace("cancelPendingAttachmentUploads()", "// removed", 1)
        v1 = INV._find_chat_outbox_recovery_violations(
            mut_store, real_phone, real_tailnet, real_settings, real_desktop
        )
        self.assertTrue(any("cancelPendingAttachmentUploads" in m for m in v1), v1)

        # Mutation 2: calling resumeForForeground AFTER store.foreground()
        mut_phone = real_phone.replace(
            "if let connection, connection.network == \"tailscale\" {\n"
            "            tailnet.resumeForForeground(peer: connection.baseURL.host)\n"
            "        }",
            "// moved after",
            1,
        ).replace(
            "store.foreground()",
            "store.foreground()\n            tailnet.resumeForForeground(peer: nil)",
            1,
        )
        v2 = INV._find_chat_outbox_recovery_violations(
            real_store, mut_phone, real_tailnet, real_settings, real_desktop
        )
        self.assertTrue(any("BEFORE store.foreground()" in m for m in v2), v2)

        # Mutation 3: dropping outboxDiagnosticsSummary() from iOS SettingsView
        mut_settings = real_settings.replace("store.outboxDiagnosticsSummary()", "[:]")
        v3 = INV._find_chat_outbox_recovery_violations(
            real_store, real_phone, real_tailnet, mut_settings, real_desktop
        )
        self.assertTrue(any("SettingsView.swift" in m for m in v3), v3)

    def test_mobile_chat_delivery_fundamentals_guard_is_falsifiable(self) -> None:
        momo_bridge = (ROOT / "Vendor/TailscaleKit/momo_client_bridge.go").read_text(encoding="utf-8")
        embedded_tailnet = (ROOT / "Apps/ClientUI/Network/EmbeddedTailnet.swift").read_text(encoding="utf-8")
        tailnet_transport = (ROOT / "Apps/ClientUI/Network/EmbeddedTailnetTransport.swift").read_text(encoding="utf-8")
        relay_transport = (ROOT / "Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/RelayTransport.swift").read_text(encoding="utf-8")
        priority_gate = (ROOT / "Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/TransportPriorityGate.swift").read_text(encoding="utf-8")
        phone_runtime = (ROOT / "Apps/iPhoneApp/Bootstrap/PhoneRuntime.swift").read_text(encoding="utf-8")
        ctx_server = (ROOT / "Apps/MacApp/Context/context_server.py").read_text(encoding="utf-8")
        momo_memory = (ROOT / "Apps/MacApp/Context/momo_memory.py").read_text(encoding="utf-8")
        diag_bundle = (ROOT / "Apps/MacApp/Runtime/diagnostics_bundle.py").read_text(encoding="utf-8")
        tailnet_diag = (ROOT / "Apps/ClientUI/Network/TailnetDiagnostics.swift").read_text(encoding="utf-8")

        args = (
            momo_bridge, embedded_tailnet, tailnet_transport, relay_transport,
            priority_gate, phone_runtime, ctx_server, momo_memory, diag_bundle, tailnet_diag,
        )
        self.assertEqual(INV._find_mobile_chat_delivery_fundamentals_violations(*args), [])

        # Mutation 1: re-introducing synchronous illustrations.reconcile(store) on GET /v1/life-illustrations/
        mut_ctx = ctx_server.replace(
            "illustrations = LifeIllustrations(service.data)\n",
            "illustrations = LifeIllustrations(service.data)\n                        illustrations.reconcile(store)\n",
            1,
        )
        v1 = INV._find_mobile_chat_delivery_fundamentals_violations(
            momo_bridge, embedded_tailnet, tailnet_transport, relay_transport,
            priority_gate, phone_runtime, mut_ctx, momo_memory, diag_bundle, tailnet_diag,
        )
        self.assertTrue(any("context_server.py" in m and "reconcile" in m for m in v1), v1)

        # Mutation 2: re-introducing external HomeDERPHealthPolicy poller
        mut_tailnet = embedded_tailnet + "\nstruct HomeDERPHealthPolicy {}\n"
        v2 = INV._find_mobile_chat_delivery_fundamentals_violations(
            momo_bridge, mut_tailnet, tailnet_transport, relay_transport,
            priority_gate, phone_runtime, ctx_server, momo_memory, diag_bundle, tailnet_diag,
        )
        self.assertTrue(any("HomeDERPHealthPolicy" in m for m in v2), v2)

        # Mutation 3: dropping persisted memory revision index
        mut_mem = momo_memory.replace(".memory-revision-index.json", "disabled")
        v3 = INV._find_mobile_chat_delivery_fundamentals_violations(
            momo_bridge, embedded_tailnet, tailnet_transport, relay_transport,
            priority_gate, phone_runtime, ctx_server, mut_mem, diag_bundle, tailnet_diag,
        )
        self.assertTrue(any("momo_memory.py" in m for m in v3), v3)

        # Mutation 4: forgetting remoteAgent?.active == true guard in PhoneRuntime background audio yield
        mut_runtime = phone_runtime.replace(
            "remoteAgent?.active == true && remoteAgent?.store?.hasPendingForegroundChatSync == true",
            "remoteAgent?.store?.hasPendingForegroundChatSync == true",
        )
        v4 = INV._find_mobile_chat_delivery_fundamentals_violations(
            momo_bridge, embedded_tailnet, tailnet_transport, relay_transport,
            priority_gate, mut_runtime, ctx_server, momo_memory, diag_bundle, tailnet_diag,
        )
        self.assertTrue(any("PhoneRuntime.swift" in m for m in v4), v4)

    def test_phone_header_viewport_guard_is_falsifiable(self) -> None:
        real_src = (ROOT / "Apps/ClientUI/ClientPageSurface.swift").read_text(encoding="utf-8")
        self.assertEqual(INV._find_phone_header_viewport_violations(real_src), [])

        # Positive control: optional measuredInset with nil-only initialInset fallback (valid PR #420 shape)
        optional_good = """
struct PhoneHeaderViewport<Content: View>: View {
    private static var initialInset: CGFloat { 160 }
    @ViewBuilder var content: (CGFloat) -> Content
    @State private var visibleMinY: CGFloat?
    @State private var drawingMinY: CGFloat?

    private var measuredInset: CGFloat? {
        guard let visibleMinY, let drawingMinY else { return nil }
        return max(0, visibleMinY - drawingMinY)
    }

    var body: some View {
        Color.clear
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { value in
                if visibleMinY.map({ abs($0 - value) > 0.5 }) ?? true { visibleMinY = value }
            }
            .overlay {
                content(measuredInset ?? Self.initialInset)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { value in
                        if drawingMinY.map({ abs($0 - value) > 0.5 }) ?? true { drawingMinY = value }
                    }
                    .ignoresSafeArea(.container, edges: .top)
            }
    }
}
"""
        self.assertEqual(INV._find_phone_header_viewport_violations(optional_good), [])

        # Mutation 1 (PR #420 B1): silent `<= 0.5` flatMap fallback masks `drawingMinY == visibleMinY` regressions
        mut_flatmap = optional_good.replace(
            "content(measuredInset ?? Self.initialInset)",
            "content(measuredInset.flatMap { $0 > 0.5 ? $0 : nil } ?? Self.initialInset)",
        )
        v_flatmap = INV._find_phone_header_viewport_violations(mut_flatmap)
        self.assertEqual(len(v_flatmap), 1, v_flatmap)
        self.assertIn("silently suppress", v_flatmap[0])

        # Mutation 2: ternary silent zero suppression
        mut_ternary = optional_good.replace(
            "content(measuredInset ?? Self.initialInset)",
            "content((measuredInset ?? 0) > 0.5 ? (measuredInset ?? 0) : Self.initialInset)",
        )
        v_ternary = INV._find_phone_header_viewport_violations(mut_ternary)
        self.assertEqual(len(v_ternary), 1, v_ternary)

        # Mutation 3 (3ff6911): `.ignoresSafeArea` placed before `drawingMinY = value`
        mut_order = optional_good.replace(
            ".onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { value in\n"
            "                        if drawingMinY.map({ abs($0 - value) > 0.5 }) ?? true { drawingMinY = value }\n"
            "                    }\n"
            "                    .ignoresSafeArea(.container, edges: .top)",
            ".ignoresSafeArea(.container, edges: .top)\n"
            "                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { value in\n"
            "                        if drawingMinY.map({ abs($0 - value) > 0.5 }) ?? true { drawingMinY = value }\n"
            "                    }",
        )
        v_order = INV._find_phone_header_viewport_violations(mut_order)
        self.assertEqual(len(v_order), 1, v_order)
        self.assertIn("BEFORE", v_order[0])

        # Mutation 4: GeometryReader regression
        mut_geo = optional_good.replace("Color.clear", "GeometryReader { _ in Color.clear }")
        v_geo = INV._find_phone_header_viewport_violations(mut_geo)
        self.assertEqual(len(v_geo), 1, v_geo)
        self.assertIn("GeometryReader", v_geo[0])

    def test_core_memory_mcp_schema_guard_is_falsifiable(self) -> None:
        real_src = (ROOT / "Apps/MacApp/Runtime/backends/agy/mcp_bridge.py").read_text(encoding="utf-8")
        self.assertEqual(INV._find_core_memory_mcp_schema_violations(real_src), [])

        good_mcp = """
TOOLS = [
    {
        "name": "momo_update_core_memory",
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {"type": "string", "enum": ["add", "patch", "remove"]},
                "operations": {
                    "type": "array",
                    "items": {
                        "type": "object",
                        "properties": {
                            "action": {"type": "string", "enum": ["add", "patch", "remove"]},
                        },
                    },
                },
            },
        },
    }
]
"""
        self.assertEqual(INV._find_core_memory_mcp_schema_violations(good_mcp), [])
        bad_nested = good_mcp.replace(
            '"action": {"type": "string", "enum": ["add", "patch", "remove"]},\n                        }',
            '"action": {"type": "string", "enum": ["add", "remove"]},\n                        }',
        )
        v_nested = INV._find_core_memory_mcp_schema_violations(bad_nested)
        self.assertEqual(len(v_nested), 1, v_nested)
        self.assertIn("operations.items.properties.action.enum", v_nested[0])

    def test_dream_location_timeline_parity_guard_is_falsifiable(self) -> None:
        dr_src = (ROOT / "Apps/MacApp/Context/daily_review.py").read_text(encoding="utf-8")
        pc_src = (ROOT / "Apps/MacApp/Context/personal_context.py").read_text(encoding="utf-8")
        rt_src = (ROOT / "Apps/MacApp/Runtime/superagent_runtime.py").read_text(encoding="utf-8")
        self.assertEqual(INV._find_dream_location_timeline_parity_violations(dr_src, pc_src, rt_src), [])

        # Mutation 1: enqueue stops calling _location_timeline_summary
        bad_enqueue = dr_src.replace(
            "location_summary = _location_timeline_summary(store, now)",
            "location_summary = None",
            1,
        )
        v1 = INV._find_dream_location_timeline_parity_violations(bad_enqueue, pc_src, rt_src)
        self.assertTrue(any("enqueue" in v for v in v1), v1)

        # Mutation 2: prompt stops attaching location_timeline_summary in final_synthesis_context
        bad_prompt = dr_src.replace(
            "synth_location = _location_timeline_summary(store, now_ts)",
            "synth_location = None",
            1,
        )
        v2 = INV._find_dream_location_timeline_parity_violations(bad_prompt, pc_src, rt_src)
        self.assertTrue(any("prompt" in v for v in v2), v2)

        # Mutation 3: personal_context drops progressive convergence guidance
        bad_pc = pc_src.replace("渐进式证据收敛", "旧版保守约束")
        v3 = INV._find_dream_location_timeline_parity_violations(dr_src, bad_pc, rt_src)
        self.assertTrue(any("personal_context.py" in v for v in v3), v3)

        # Mutation 4: MOMO_PROMPT_CONFIG drops general anti-population-prior discipline
        bad_rt = rt_src.replace("不拿大众默认先验代填空白", "普通回复规则")
        v4 = INV._find_dream_location_timeline_parity_violations(dr_src, pc_src, bad_rt)
        self.assertTrue(any("superagent_runtime.py" in v for v in v4), v4)

    def test_recording_summary_identity_guard_is_falsifiable(self) -> None:
        rs_src = (ROOT / "Apps/MacApp/Context/recording_summary.py").read_text(encoding="utf-8")
        cs_src = (ROOT / "Apps/MacApp/Context/context_store.py").read_text(encoding="utf-8")
        li_src = (ROOT / "Apps/MacApp/Context/life_illustrations.py").read_text(encoding="utf-8")
        self.assertEqual(INV._find_recording_summary_identity_violations(rs_src, cs_src, li_src), [])

        bad_rs = rs_src.replace("fingerprint = content_fingerprint(text)", "fingerprint = digest(text)", 1)
        self.assertTrue(any("enqueue" in v for v in INV._find_recording_summary_identity_violations(bad_rs, cs_src, li_src)))

        bad_cs = cs_src.replace('SELECT revision, payload FROM sources', 'SELECT payload FROM sources', 1)
        self.assertTrue(any("list_sources" in v for v in INV._find_recording_summary_identity_violations(rs_src, bad_cs, li_src)))

        bad_li = li_src.replace("recording_summary.content_fingerprint(w_text)", "digest(w_text)", 1)
        self.assertTrue(any("life_illustrations.py" in v for v in INV._find_recording_summary_identity_violations(rs_src, cs_src, bad_li)))

    def test_mobile_summary_cache_sync_guard_is_falsifiable(self) -> None:
        args = [
            (ROOT / "Apps/MacApp/Context/recording_summary.py").read_text(encoding="utf-8"),
            (ROOT / "Apps/MacApp/Context/context_server.py").read_text(encoding="utf-8"),
            (ROOT / "Apps/MacApp/Access/access_server.py").read_text(encoding="utf-8"),
            (ROOT / "Apps/MacApp/Access/rtc_transport.py").read_text(encoding="utf-8"),
            (ROOT / "Apps/ClientUI/Network/TailnetDiagnostics.swift").read_text(encoding="utf-8"),
            (ROOT / "Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/RecordingSummaryClient.swift").read_text(encoding="utf-8"),
            (ROOT / "Apps/iPhoneApp/Features/RemoteAgent/PhoneRecordingSummaries.swift").read_text(encoding="utf-8"),
            (ROOT / "Apps/iPhoneApp/Features/Library/TimelineModel.swift").read_text(encoding="utf-8"),
            (ROOT / "Apps/iPhoneApp/Features/RemoteAgent/PhoneRemoteAgent.swift").read_text(encoding="utf-8"),
            (ROOT / "Apps/AndroidApp/app/src/main/java/com/momoagent/android/remote/ContextStore.kt").read_text(encoding="utf-8"),
            (ROOT / "Apps/AndroidApp/app/src/main/java/com/momoagent/android/ui/AppViewModel.kt").read_text(encoding="utf-8"),
        ]
        self.assertEqual(INV._find_mobile_summary_cache_sync_violations(*args), [])

        bad_rs = list(args)
        bad_rs[0] = bad_rs[0].replace("math.isfinite(cursor_ts)", "True", 1)
        self.assertTrue(any("list_completed_summaries" in v for v in INV._find_mobile_summary_cache_sync_violations(*bad_rs)))

        bad_phone = list(args)
        bad_phone[6] = bad_phone[6].replace("byFingerprint", "legacyOnly")
        self.assertTrue(any("PhoneRecordingSummaries.swift" in v for v in INV._find_mobile_summary_cache_sync_violations(*bad_phone)))

        bad_timeline = list(args)
        bad_timeline[7] = bad_timeline[7].replace("let summaries: [String: String]?", "")
        self.assertTrue(any("TimelineModel.swift" in v for v in INV._find_mobile_summary_cache_sync_violations(*bad_timeline)))

        bad_android = list(args)
        bad_android[9] = bad_android[9].replace('"sources-cache-v1.json"', '"none"')
        self.assertTrue(any("Android ContextStore.kt" in v for v in INV._find_mobile_summary_cache_sync_violations(*bad_android)))

    def test_conversation_events_migration_parity_guard_is_falsifiable(self) -> None:
        conv_src = (ROOT / "Apps/MacApp/Runtime/conversation_store.py").read_text(encoding="utf-8")
        # Positive control: current origin/main conversation_store.py has only single-row upserts.
        self.assertEqual(INV._find_conversation_events_migration_parity_violations(conv_src), [])

        # Mutation 1 (real PR #447 bug shape): bulk migration loop updating messages.attachments_json
        # without reconciling conversation_events (even if a docstring mentions conversation_events).
        buggy_loop = """
class ProductStore:
    def externalize_inline_text_attachments(self):
        \"\"\"Docstring mentioning UPDATE conversation_events must not satisfy the check.\"\"\"
        rows = self.db.execute("SELECT id, attachments_json FROM messages WHERE attachments_json IS NOT NULL").fetchall()
        with self.db:
            for row in rows:
                self.db.execute("UPDATE messages SET attachments_json=? WHERE id=?", ("[]", row["id"]))
"""
        v1 = INV._find_conversation_events_migration_parity_violations(buggy_loop)
        self.assertTrue(any("externalize_inline_text_attachments" in v for v in v1), v1)

        # Mutation 2: indirect SQL variable + executemany bulk update without conversation_events.
        buggy_many = """
class ProductStore:
    def rewrite_all(self, pairs):
        sql = "UPDATE messages SET content=? WHERE id=?"
        self.db.executemany(sql, pairs)
"""
        v2 = INV._find_conversation_events_migration_parity_violations(buggy_many)
        self.assertTrue(any("rewrite_all" in v for v in v2), v2)

        # Mutation 3: multi-row UPDATE messages without WHERE id=/source_key=/seq= and no loop.
        buggy_multirow = """
class ProductStore:
    def clear_old_attachments(self):
        self.db.execute("UPDATE messages SET attachments_json=NULL WHERE role='assistant'")
"""
        v3 = INV._find_conversation_events_migration_parity_violations(buggy_multirow)
        self.assertTrue(any("clear_old_attachments" in v for v in v3), v3)

        # Positive control 2: direct UPDATE conversation_events inside the migration passes.
        fixed_direct = """
class ProductStore:
    def externalize_inline_text_attachments(self):
        rows = self.db.execute("SELECT id, attachments_json FROM messages WHERE attachments_json IS NOT NULL").fetchall()
        with self.db:
            for row in rows:
                self.db.execute("UPDATE messages SET attachments_json=? WHERE id=?", ("[]", row["id"]))
            for ev in self.db.execute("SELECT cursor, payload FROM conversation_events WHERE kind='message.created'"):
                self.db.execute("UPDATE conversation_events SET payload=? WHERE cursor=?", ("{}", ev["cursor"]))
"""
        self.assertEqual(INV._find_conversation_events_migration_parity_violations(fixed_direct), [])

        # Positive control 3: delegating conversation_events reconciliation to a same-class helper passes.
        fixed_helper = """
class ProductStore:
    def externalize_inline_text_attachments(self):
        with self.db:
            for row in self.db.execute("SELECT id FROM messages"):
                self.db.execute("UPDATE messages SET attachments_json=? WHERE id=?", ("[]", row["id"]))
            self._reconcile_event_payloads()

    def _reconcile_event_payloads(self):
        self.db.execute("UPDATE conversation_events SET payload=? WHERE cursor=?", ("{}", 1))
"""
        self.assertEqual(INV._find_conversation_events_migration_parity_violations(fixed_helper), [])

    def test_attachment_preview_hygiene_guard_is_falsifiable(self) -> None:
        att_src = (ROOT / "Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/AgentAttachment.swift").read_text(encoding="utf-8")
        pres_src = (ROOT / "Apps/ClientUI/AttachmentPresentation.swift").read_text(encoding="utf-8")
        # Positive control: current origin/main passes cleanly.
        self.assertEqual(INV._find_attachment_preview_hygiene_violations(att_src, pres_src), [])

        # Mutation 1: full-string text.lowercased() scan in isImmersiveStory (missing .prefix()).
        bad_att = att_src.replace("String(text.prefix(4_096)).lowercased()", "text.lowercased()", 1)
        v1 = INV._find_attachment_preview_hygiene_violations(bad_att, pres_src)
        self.assertTrue(any("isImmersiveStory" in v for v in v1), v1)

        # Mutation 2: synchronous writeTemporaryExportFile() on MainActor (Task.detached removed).
        bad_export = pres_src.replace(
            "guard let url = await Task.detached(priority: .utility, operation: {\n            item.writeTemporaryExportFile()\n        }).value else {",
            "guard let url = item.writeTemporaryExportFile() else {",
            1,
        )
        v2 = INV._find_attachment_preview_hygiene_violations(att_src, bad_export)
        self.assertTrue(any("prepareExportFile" in v for v in v2), v2)

        # Mutation 3: bare .task { await loadAndPrepareAttachment() } without identity key.
        bad_task = pres_src.replace(".task(id: loadTaskID)", ".task")
        v3 = INV._find_attachment_preview_hygiene_violations(att_src, bad_task)
        self.assertTrue(any(".task(id:)" in v for v in v3), v3)

        # Mutation 4 (real PR #447 bug shape): Story loading helper renders ProgressView in unconditional
        # `if remoteLoadFailed { ... } else { ProgressView() }` without gating on `loadingRemote`,
        # AND macOS charcoal Story container renders native loading chrome without `.preferredColorScheme(.dark)`.
        story_bug_snippet = """
    @ViewBuilder
    private func immersiveStoryContainer(html: String?) -> some View {
        #if os(macOS)
        ZStack {
            if let html {
                Text(html)
            } else {
                immersiveStoryLoadingContent
            }
        }
        #else
        ZStack {
            if let html {
                Text(html)
            } else {
                immersiveStoryLoadingContent
            }
        }
        .preferredColorScheme(.dark)
        #endif
    }

    @ViewBuilder
    private var immersiveStoryLoadingContent: some View {
        if remoteLoadFailed {
            Button("重试") { loadNonce &+= 1 }.buttonStyle(.bordered)
        } else {
            ProgressView()
        }
    }
"""
        bad_story_pres = pres_src.replace("    private func handleStoryURL(", story_bug_snippet + "\n    private func handleStoryURL(", 1)
        v4 = INV._find_attachment_preview_hygiene_violations(att_src, bad_story_pres)
        self.assertTrue(any("immersiveStoryLoadingContent" in v and "loadingRemote" in v for v in v4), v4)
        self.assertTrue(any("immersiveStoryContainer" in v and "preferredColorScheme(.dark)" in v for v in v4), v4)

        # Positive control 2: gating ProgressView on loadingRemote + adding macOS .preferredColorScheme(.dark) passes.
        fixed_story_snippet = story_bug_snippet.replace(
            "        #else",
            "        .preferredColorScheme(.dark)\n        #else",
            1,
        ).replace(
            """        if remoteLoadFailed {
            Button("重试") { loadNonce &+= 1 }.buttonStyle(.bordered)
        } else {
            ProgressView()
        }""",
            """        if loadingRemote || (!remoteLoadFailed && activeAttachment.needsRemotePayload) {
            ProgressView()
        } else {
            Button("重试") { loadNonce &+= 1 }.buttonStyle(.bordered)
        }""",
            1,
        )
        good_story_pres = pres_src.replace("    private func handleStoryURL(", fixed_story_snippet + "\n    private func handleStoryURL(", 1)
        self.assertEqual(INV._find_attachment_preview_hygiene_violations(att_src, good_story_pres), [])

        # Mutation 5 (Android AttachmentViewer.kt): positive control + export preview fallback, paren-in-string,
        # and loadFailed preview-null variants (including reversed null ==, grouped parens, and isNullOrBlank).
        good_android_viewer = """
        @Composable
        fun RichAttachmentPreview(attachment: AgentAttachment, action: String) {
            if (attachment.name != "(" && action == "export" && !exportedOnce) {
                Log.d("att", "hasPreview=${attachment.preview != null}")
                val payload = remoteBytes ?: attachment.data?.let(::decodeBase64)
                if (payload != null) { shareAttachmentBytes(context, payload, attachment.name, attachment.mediaType) }
            }
            val hasImagePreviewFallback = attachment.kind == "image" && !attachment.isVideoDocument && attachment.preview != null
            if (loadFailed && remoteText.isNullOrBlank() && remoteBytes == null && !hasImagePreviewFallback) {
                GlassDialog(onDismiss = onClose, onConfirm = { reloadNonce += 1 }) { Text(stringResource(R.string.chat_load_failed)) }
                return
            }
        }
        """
        self.assertEqual(INV._find_attachment_preview_hygiene_violations(att_src, pres_src, good_android_viewer), [])
        bad_export_and_retry = good_android_viewer.replace(
            "attachment.data?.let(::decodeBase64)",
            "attachment.data?.let(::decodeBase64) ?: attachment.preview?.let(::decodeBase64)",
            1,
        ).replace("!hasImagePreviewFallback", "attachment.preview == null", 1)
        v5 = INV._find_attachment_preview_hygiene_violations(att_src, pres_src, bad_export_and_retry)
        self.assertTrue(any("export path" in v and "attachment.preview" in v for v in v5), v5)
        self.assertTrue(any("loadFailed" in v and "attachment.preview == null" in v for v in v5), v5)
        for bad_clause in ("null == attachment.preview", "(remoteBytes == null && attachment.preview == null)", "attachment.preview.isNullOrBlank()"):
            v_variant = INV._find_attachment_preview_hygiene_violations(
                att_src, pres_src, good_android_viewer.replace("!hasImagePreviewFallback", bad_clause, 1)
            )
            self.assertTrue(any("loadFailed" in v for v in v_variant), (bad_clause, v_variant))

    def test_architecture_invariant_helpers_are_wired_tested_and_ratcheted(self) -> None:
        """Enforce CODING_STANDARDS.md §6 mechanically: every `_find_*_violations` helper must be
        wired into `main()` and exercised in this test module, and inline raw-substring `check("..." in ...)`
        calls in `main()` must not grow beyond the frozen legacy baseline.
        """
        inv_path = ROOT / "Tests/Support/check-architecture-invariants.py"
        inv_src = inv_path.read_text(encoding="utf-8")
        test_src = Path(__file__).read_text(encoding="utf-8")
        tree = ast.parse(inv_src, filename=str(inv_path))

        helpers = [
            node.name
            for node in tree.body
            if isinstance(node, ast.FunctionDef)
            and node.name.startswith("_find_")
            and node.name.endswith("_violations")
        ]
        self.assertGreaterEqual(len(helpers), 25)

        main_fn = next(
            node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name == "main"
        )
        main_calls = {
            node.func.id
            for node in ast.walk(main_fn)
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Name)
        }
        unwired = [name for name in helpers if name not in main_calls]
        self.assertEqual(unwired, [], f"Unwired invariant helper(s) in check-architecture-invariants.py: {unwired}")

        test_tree = ast.parse(test_src, filename=str(Path(__file__)))
        tested_attrs = {
            node.attr
            for node in ast.walk(test_tree)
            if isinstance(node, ast.Attribute)
        }
        untested = [name for name in helpers if name not in tested_attrs]
        self.assertEqual(
            untested,
            [],
            f"Invariant helper(s) missing falsifiable mutation tests in test_architecture_invariants.py: {untested}",
        )

        # Prevent bypassing the ratchet by calling check() or mutating FAILURES in side helpers outside main().
        stray_global_checkers = [
            node.name
            for node in tree.body
            if isinstance(node, ast.FunctionDef)
            and node.name not in {"read", "check", "main"}
            and any(isinstance(n, ast.Name) and n.id in {"FAILURES", "check"} for n in ast.walk(node))
        ]
        self.assertEqual(
            stray_global_checkers,
            [],
            f"Only read/check/main may reference FAILURES or check(): found {stray_global_checkers}",
        )

        # Ratchet legacy inline checks in `main()` across ALL forms (`check(...)` and direct
        # non-helper `FAILURES` mutations): new invariants must live in testable
        # `_find_*_violations(...)` helpers with mutation tests (CODING_STANDARDS.md §6).
        tested_find_helpers = frozenset(
            node.name
            for node in tree.body
            if isinstance(node, ast.FunctionDef)
            and node.name.startswith("_find_")
            and node.name in tested_attrs
        )
        raw_substring_checks, total_check_calls, non_helper_failure_lines = _inspect_main_inline_invariants(
            tree,
            allowed_helpers=tested_find_helpers,
        )
        self.assertLessEqual(
            raw_substring_checks,
            192,
            f"main() has {raw_substring_checks} inline raw-substring check() calls (frozen baseline: 192). "
            "Write new architecture invariants as testable `_find_*_violations(...)` helpers with mutation tests "
            "per CODING_STANDARDS.md §6 instead of appending whole-file substring checks.",
        )
        self.assertLessEqual(
            total_check_calls,
            226,
            f"main() has {total_check_calls} inline check() references (frozen baseline: 226). "
            "Write new architecture invariants as testable `_find_*_violations(...)` helpers with mutation tests "
            "per CODING_STANDARDS.md §6 instead of adding ad-hoc inline check() calls.",
        )
        self.assertLessEqual(
            len(non_helper_failure_lines),
            3,
            f"main() has {len(non_helper_failure_lines)} non-helper FAILURES mutation(s) at line(s) "
            f"{non_helper_failure_lines} (frozen baseline: 3). Write new architecture invariants as testable "
            "`_find_*_violations(...)` helpers with mutation tests per CODING_STANDARDS.md §6 instead of "
            "appending directly to FAILURES inside main().",
        )

        # Invariant AST scanners must fail closed on SyntaxError (never silent continue/pass/return set()).
        silent_syntax_lines = _find_silent_syntax_swallow_lines(tree)
        self.assertEqual(
            silent_syntax_lines,
            [],
            f"check-architecture-invariants.py has silent fail-open `except SyntaxError` handler(s) at line(s) "
            f"{silent_syntax_lines}; record a violation or return `None` instead of skipping/returning empty "
            "(CODING_STANDARDS.md §6).",
        )

    def test_silent_syntax_swallow_meta_guard_is_falsifiable(self) -> None:
        compliant = """
def extractor(src):
    try:
        return ast.parse(src)
    except SyntaxError:
        return None

def scanner(files):
    violations = []
    for f in files:
        try:
            ast.parse(f)
        except (OSError, SyntaxError) as exc:
            violations.append(f"syntax: {exc}")
            continue
    return violations

def single(src):
    try:
        ast.parse(src)
    except SyntaxError as exc:
        return [f"syntax: {exc}"]
    return []

def combo(src, violations):
    try:
        ast.parse(src)
    except SyntaxError as exc:
        return [*violations, f"syntax: {exc}"]
    return violations

def set_accum(src, errors, flag):
    try:
        ast.parse(src)
    except SyntaxError as exc:
        if flag:
            errors.add(f"a: {exc}")
        else:
            errors.add(f"b: {exc}")

def optional_import():
    try:
        import yaml
        return yaml
    except Exception:
        pass
"""
        self.assertEqual(_find_silent_syntax_swallow_lines(ast.parse(compliant)), [])

        for label, snippet in (
            ("continue", "for p in xs:\n    try:\n        ast.parse(p)\n    except SyntaxError:\n        continue\n"),
            ("tuple continue", "for p in xs:\n    try:\n        ast.parse(p)\n    except (OSError, SyntaxError):\n        continue\n"),
            ("qualified SyntaxError", "for p in xs:\n    try:\n        ast.parse(p)\n    except builtins.SyntaxError:\n        continue\n"),
            ("IndentationError", "for p in xs:\n    try:\n        ast.parse(p)\n    except IndentationError:\n        continue\n"),
            ("broad Exception on ast.parse", "for p in xs:\n    try:\n        ast.parse(p)\n    except Exception:\n        continue\n"),
            ("bare except on ast.parse", "for p in xs:\n    try:\n        ast.parse(p)\n    except:\n        continue\n"),
            ("pass", "try:\n    ast.parse(s)\nexcept SyntaxError:\n    pass\n"),
            ("bare return", "def f(s):\n    try:\n        ast.parse(s)\n    except SyntaxError:\n        return\n"),
            ("empty list", "def f(s):\n    try:\n        ast.parse(s)\n    except SyntaxError:\n        return []\n"),
            ("empty set", "def f(s):\n    try:\n        ast.parse(s)\n    except SyntaxError:\n        return set()\n"),
            ("empty tuple pair", "def f(s):\n    try:\n        ast.parse(s)\n    except SyntaxError:\n        return (set(), set())\n"),
            ("wrapped unmodified vars", "def f(s, parsed, errors):\n    try:\n        ast.parse(s)\n    except SyntaxError:\n        return (parsed, errors)\n"),
            ("nested empty lists", "def f(s):\n    try:\n        ast.parse(s)\n    except SyntaxError:\n        return [[[]]]\n"),
            ("empty f-string", 'def f(s):\n    try:\n        ast.parse(s)\n    except SyntaxError:\n        return f""\n'),
            ("unmodified var", "def f(s):\n    violations = []\n    try:\n        ast.parse(s)\n    except SyntaxError:\n        return violations\n"),
            ("non-violation append", "for p in xs:\n    try:\n        ast.parse(p)\n    except SyntaxError:\n        skipped.append(p)\n        continue\n"),
            ("empty extend", "for p in xs:\n    try:\n        ast.parse(p)\n    except SyntaxError:\n        violations.extend([])\n        continue\n"),
            ("counter augassign", "for p in xs:\n    try:\n        ast.parse(p)\n    except SyntaxError:\n        skipped += 1\n        continue\n"),
            ("nested def return None", "for p in xs:\n    try:\n        ast.parse(p)\n    except SyntaxError:\n        def _noop():\n            return None\n        continue\n"),
            ("one-armed if", 'for p in xs:\n    try:\n        ast.parse(p)\n    except SyntaxError:\n        if flag:\n            violations.append("err")\n        continue\n'),
        ):
            lines = _find_silent_syntax_swallow_lines(ast.parse(snippet))
            self.assertEqual(len(lines), 1, f"Meta-guard failed to flag {label}: {lines}")

    def test_main_inline_invariant_ratchet_is_falsifiable(self) -> None:
        compliant = """
def main() -> int:
    for v in sorted(_find_demo_violations(src)):
        FAILURES.append(f"demo: {v}")
    if (extra := _find_other_violations(src)):
        FAILURES.extend(extra)
    acc: list[str] = list()
    for item in items:
        acc.extend(_find_sweep_violations(item))
    for i, v in enumerate(acc):
        FAILURES.append(f"{i}: {v}")
    FAILURES.extend(f"p: {v}" for v in _find_third_violations(src))
    FAILURES += _find_a_violations(src) + _find_b_violations(src)
    try:
        ast.parse(src)
    except SyntaxError as exc:
        FAILURES.append(f"syntax: {exc}")
    if FAILURES:
        return len(FAILURES)
    return 0
"""
        self.assertEqual(_inspect_main_inline_invariants(ast.parse(compliant)), (0, 0, []))

        for label, snippet in (
            ("raw substring append", '    if "captureMeter.history" in src:\n        FAILURES.append("bypass")'),
            ("ad-hoc extend", '    FAILURES.extend(["ad-hoc"])'),
            ("ad-hoc slice assign", '    FAILURES[0:0] = ["ad-hoc"]'),
            ("FAILURES alias", '    errs = FAILURES\n    errs.append("ad-hoc")'),
            ("bound append method", '    f = FAILURES.append\n    f("ad-hoc")'),
            ("local helper shadowing", '    def _find_demo_violations(x):\n        return ["ad-hoc"]\n    FAILURES.extend(_find_demo_violations(src))'),
            ("spoofed accumulator", '    bad = _find_demo_violations(src)\n    bad.append("spoof")\n    FAILURES.extend(bad)'),
            ("aliased accumulator", '    bad = _find_demo_violations(src)\n    alias = bad\n    alias.append("spoof")\n    FAILURES.extend(bad)'),
            ("broad except smuggling", '    try:\n        ast.parse(src)\n    except (SyntaxError, Exception):\n        FAILURES.append("smuggled")'),
        ):
            mutated = compliant.replace("    return 0", f"{snippet}\n    return 0")
            _, _, lines = _inspect_main_inline_invariants(ast.parse(mutated))
            self.assertGreaterEqual(len(lines), 1, f"Ratchet failed to catch {label}")

        # Non-literal inline check() and aliased `c = check` must increment total_check_refs.
        for snippet in ('    check(re.search(r"foo", src) is None, "re")', '    c = check\n    c("foo" in src, "alias")'):
            mutated = compliant.replace("    return 0", f"{snippet}\n    return 0")
            _, total_checks, _ = _inspect_main_inline_invariants(ast.parse(mutated))
            self.assertGreaterEqual(total_checks, 1)


    def test_todo_learning_provenance_guard_is_falsifiable(self) -> None:
        tl_src = (ROOT / "Apps/MacApp/Context/todo_learning.py").read_text(encoding="utf-8")
        cf_src = (ROOT / "Apps/MacApp/Context/chat_feedback.py").read_text(encoding="utf-8")
        conn_src = (ROOT / "Apps/MacApp/Context/connectors.py").read_text(encoding="utf-8")

        self.assertEqual(INV._find_todo_learning_provenance_violations(tl_src, cf_src, conn_src), [])

        # Mutation 1: dropping proactive_preferences from build_today_todos_prompt fails.
        m1 = tl_src.replace('"proactive_preferences"', '"dropped_prefs"', 1)
        self.assertTrue(
            any("proactive_preferences" in v for v in INV._find_todo_learning_provenance_violations(m1, cf_src, conn_src))
        )

        # Mutation 2: replacing PROACTIVE_PREFERENCES_HOT_MAX_CHARS with hardcoded int fails.
        m2 = tl_src.replace("prefs_budget = PROACTIVE_PREFERENCES_HOT_MAX_CHARS", "prefs_budget = 1500", 1)
        self.assertTrue(
            any("PROACTIVE_PREFERENCES_HOT_MAX_CHARS" in v for v in INV._find_todo_learning_provenance_violations(m2, cf_src, conn_src))
        )

        # Mutation 3: removing is_structured_todo_decline_bucket scoping in _apply_add_proposal fails.
        m3 = cf_src.replace("is_structured_todo_decline_bucket(bucket)", 'bucket.source == "reading_todo"', 1)
        self.assertTrue(
            any("is_structured_todo_decline_bucket" in v for v in INV._find_todo_learning_provenance_violations(tl_src, m3, conn_src))
        )

        # Mutation 4: dropping owner_participated from recent_connector_digest fails.
        m4 = conn_src.replace('"owner_participated"', '"_dropped_part"')
        self.assertTrue(
            any("owner_participated" in v for v in INV._find_todo_learning_provenance_violations(tl_src, cf_src, m4))
        )

    def test_resumable_attachment_and_fg_delivery_guard_is_falsifiable(self) -> None:
        gw_src = (ROOT / "Apps/MacApp/Runtime/superagent_gateway.py").read_text(encoding="utf-8")
        access_src = (ROOT / "Apps/MacApp/Access/access_server.py").read_text(encoding="utf-8")
        relay_py_src = (ROOT / "Apps/MacApp/Access/relay_access.py").read_text(encoding="utf-8")
        native_relay_src = (ROOT / "Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/NativeRelayHost.swift").read_text(encoding="utf-8")
        phone_src = (ROOT / "Apps/iPhoneApp/Features/RemoteAgent/PhoneRemoteAgent.swift").read_text(encoding="utf-8")
        pcd_src = (ROOT / "Apps/iPhoneApp/Features/RemoteAgent/PhoneContextDelivery.swift").read_text(encoding="utf-8")
        tt_src = (ROOT / "Apps/ClientUI/Network/EmbeddedTailnetTransport.swift").read_text(encoding="utf-8")

        self.assertEqual(
            INV._find_resumable_attachment_and_fg_delivery_violations(
                gw_src, access_src, relay_py_src, native_relay_src, phone_src, pcd_src, tt_src
            ),
            [],
        )

        # Mutation 1: foreground startConnectedServices calls contextDelivery.request() again.
        m1 = phone_src.replace("lifeIllustrations.startPolling()\n            requestForegroundContextSync()",
                               "lifeIllustrations.startPolling()\n            contextDelivery.request()", 1)
        self.assertTrue(
            any("startConnectedServices" in v for v in INV._find_resumable_attachment_and_fg_delivery_violations(
                gw_src, access_src, relay_py_src, native_relay_src, m1, pcd_src, tt_src
            ))
        )

        # Mutation 2: removing `guard !self.active else { return }` in PhoneContextDelivery cancel closure.
        m2 = phone_src.replace(
            "guard !self.active else { return }\n                self.onAudioRelayCancel?()",
            "self.onAudioRelayCancel?()",
            1,
        )
        self.assertTrue(
            any("cancel closure" in v for v in INV._find_resumable_attachment_and_fg_delivery_violations(
                gw_src, access_src, relay_py_src, native_relay_src, m2, pcd_src, tt_src
            ))
        )

        # Mutation 3: dropping X-MoMo-Upload-Offset from access_server.py and relay_access.py.
        m3 = access_src.replace("'X-MoMo-Upload-Offset'", "'X-MoMo-Dropped'")
        self.assertTrue(
            any("X-MoMo-Upload-Offset" in v for v in INV._find_resumable_attachment_and_fg_delivery_violations(
                gw_src, m3, relay_py_src, native_relay_src, phone_src, pcd_src, tt_src
            ))
        )
        m3b = native_relay_src.replace('"x-momo-upload-sha256"', '"x-momo-dropped"')
        self.assertTrue(
            any("NativeRelayHost.swift" in v for v in INV._find_resumable_attachment_and_fg_delivery_violations(
                gw_src, access_src, relay_py_src, m3b, phone_src, pcd_src, tt_src
            ))
        )

        # Mutation 4: reverting >32 KiB retry block in EmbeddedTailnetTransport.swift.
        m4 = tt_src.replace("if isLargeBody, code != .badURL {", "if (code == .timedOut || code == .networkConnectionLost), isLargeBody {", 1)
        self.assertTrue(
            any("canRetryBeforeResponse" in v for v in INV._find_resumable_attachment_and_fg_delivery_violations(
                gw_src, access_src, relay_py_src, native_relay_src, phone_src, pcd_src, m4
            ))
        )

    def test_watch_test_run_defaults_isolation_guard_is_falsifiable(self) -> None:
        watch_app_root = ROOT / "Apps/WatchApp"
        watch_sources = {
            p.relative_to(ROOT).as_posix(): p.read_text(encoding="utf-8")
            for p in sorted(watch_app_root.rglob("*.swift"))
            if ".build" not in p.parts and "Tests" not in p.parts
        }
        comp_rel = "Apps/WatchApp/Bootstrap/WatchComposition.swift"
        capture_rel = "Apps/WatchApp/Features/Capture/CaptureView.swift"
        comp_src = watch_sources[comp_rel]

        # Positive control: current WatchApp passes cleanly.
        self.assertEqual(INV._find_watch_test_run_defaults_isolation_violations(watch_sources, comp_src), [])

        # Mutation 1: multiline @AppStorage, wrappedValue:, .setValue, and non-prefixed @AppStorage all fail when unreset.
        m1_sources = dict(watch_sources)
        m1_sources[capture_rel] = (
            m1_sources[capture_rel]
            + '\n@AppStorage(\n    wrappedValue: "mute",\n    "momo.watch.unresetPref"\n) private var unresetPrefRaw: String\n'
            + 'UserDefaults.standard.setValue(true, forKey: "momo.watch.kvcPref")\n'
            + '@AppStorage("watchExtraFlag") private var extraFlag = false\n'
        )
        m1_violations = INV._find_watch_test_run_defaults_isolation_violations(m1_sources, comp_src)
        for expected in ("momo.watch.unresetPref", "momo.watch.kvcPref", "watchExtraFlag"):
            self.assertTrue(any(expected in v for v in m1_violations), f"Missing violation for {expected}: {m1_violations}")

        # Mutation 2: comment-only, string-literal, and raw-string mentions do not trigger false positives.
        m2_sources = dict(watch_sources)
        m2_sources[capture_rel] = (
            m2_sources[capture_rel]
            + '\n// @AppStorage("momo.watch.commentOnly") private var ignored = false\n'
            + '/* @AppStorage("momo.watch.blockComment") private var ignored2 = false */\n'
            + 'let doc1 = "@AppStorage(\\"momo.watch.inString\\")"\n'
            + 'let doc2 = """\n@AppStorage("momo.watch.inMultiline")\ndefaults.set(true, forKey: "momo.watch.setInStr")\n"""\n'
            + 'let doc3 = #"prefix "q" @AppStorage("momo.watch.inRawString")"#\n'
        )
        self.assertEqual(INV._find_watch_test_run_defaults_isolation_violations(m2_sources, comp_src), [])

        # Mutation 3: removing an explicit removeObject(forKey:) OR deleting sentinel persistence fails.
        m3_comp = comp_src.replace('defaults.removeObject(forKey: "momo.watch.faceStyle")', "", 1)
        self.assertTrue(any("momo.watch.faceStyle" in v for v in INV._find_watch_test_run_defaults_isolation_violations(watch_sources, m3_comp)))
        m3b_comp = comp_src.replace('defaults.set(runID.uuidString, forKey: "momo.watch.lastTestRunID")', "", 1)
        self.assertTrue(any("lastTestRunID" in v for v in INV._find_watch_test_run_defaults_isolation_violations(watch_sources, m3b_comp)))

        # Mutation 4: dynamic momo.watch.* prefix sweep (using sentinel local const + continue guard) passes for momo.watch.* keys,
        # but still flags non-prefixed @AppStorage keys that escape the sweep.
        m4_sources = dict(watch_sources)
        m4_sources[capture_rel] = (
            m4_sources[capture_rel]
            + '\n@AppStorage("momo.watch.extraPref") private var extraPrefRaw = "mute"\n'
        )
        m4_comp = comp_src.replace(
            'if defaults.string(forKey: "momo.watch.lastTestRunID") != runID.uuidString {\n'
            '                defaults.set(runID.uuidString, forKey: "momo.watch.lastTestRunID")\n'
            '                defaults.removeObject(forKey: "momo.watch.faceModeEnabled")\n'
            '                defaults.removeObject(forKey: "momo.watch.faceStyle")\n'
            '                defaults.removeObject(forKey: "momo.watch.rightButtonRole")\n'
            '            }',
            'let sentinel = "momo.watch.lastTestRunID"\n'
            '            if defaults.string(forKey: sentinel) != runID.uuidString {\n'
            '                defaults.set(runID.uuidString, forKey: sentinel)\n'
            '                for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("momo.watch.") {\n'
            '                    if key == sentinel { continue }\n'
            '                    defaults.removeObject(forKey: key)\n'
            '                }\n'
            '            }',
            1,
        )
        self.assertNotEqual(m4_comp, comp_src)
        self.assertEqual(INV._find_watch_test_run_defaults_isolation_violations(m4_sources, m4_comp), [])
        self.assertTrue(any("watchExtraFlag" in v for v in INV._find_watch_test_run_defaults_isolation_violations(m1_sources, m4_comp)))

        # Mutation 5: bogus `.hasPrefix("momo.watch.")` + literal removeObject OR sentinel-wiping sweep fails.
        m5a_comp = comp_src.replace(
            'defaults.removeObject(forKey: "momo.watch.faceStyle")',
            'let _ = "x".hasPrefix("momo.watch.")',
            1,
        )
        self.assertTrue(any("momo.watch.faceStyle" in v for v in INV._find_watch_test_run_defaults_isolation_violations(watch_sources, m5a_comp)))
        m5b_comp = comp_src.replace(
            'defaults.removeObject(forKey: "momo.watch.faceModeEnabled")\n'
            '                defaults.removeObject(forKey: "momo.watch.faceStyle")\n'
            '                defaults.removeObject(forKey: "momo.watch.rightButtonRole")',
            'for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("momo.watch.") {\n'
            '                    defaults.removeObject(forKey: key)\n'
            '                }',
            1,
        )
        self.assertNotEqual(m5b_comp, comp_src)
        self.assertTrue(any("momo.watch.lastTestRunID" in v for v in INV._find_watch_test_run_defaults_isolation_violations(m4_sources, m5b_comp)))

    def test_watch_capture_observation_isolation_guard_is_falsifiable(self) -> None:
        capture_src = (ROOT / "Apps/WatchApp/Features/Capture/CaptureView.swift").read_text(encoding="utf-8")

        # Positive control: current CaptureView passes cleanly.
        self.assertEqual(INV._find_watch_capture_observation_isolation_violations(capture_src), [])

        # Mutation 1: reading 10 Hz captureMeter.history or displayHistory directly triggers violation.
        m1_history = capture_src + "\nprivate var leaked: [Float] { runtime.captureMeter.history }\n"
        self.assertTrue(INV._find_watch_capture_observation_isolation_violations(m1_history))
        m1_display = capture_src + "\nprivate var leakedDisplay: [Float] { runtime.captureMeter.displayHistory(at: 0) }\n"
        self.assertTrue(INV._find_watch_capture_observation_isolation_violations(m1_display))

        # Mutation 2: comments and string literals mentioning captureMeter.history must not false-positive.
        m2_benign = (
            capture_src
            + '\n// Avoid reading captureMeter.history or captureMeter.displayHistory here.\n'
            + 'private let docNote = "captureMeter.history"\n'
        )
        self.assertEqual(INV._find_watch_capture_observation_isolation_violations(m2_benign), [])

    def test_mac_composer_attachment_guard_is_falsifiable(self) -> None:
        controls = (ROOT / "Apps/ClientUI/ClientControls.swift").read_text(encoding="utf-8")
        surface = (ROOT / "Apps/ClientUI/ComposerSurface.swift").read_text(encoding="utf-8")
        renderer = (ROOT / "Apps/ClientUI/ChatRendererView.swift").read_text(encoding="utf-8")
        desktop = (ROOT / "Apps/MacApp/Desktop/DesktopViews.swift").read_text(encoding="utf-8")
        mac_app = (ROOT / "Apps/MacApp/Desktop/MoMoAgentMacApp.swift").read_text(encoding="utf-8")

        # Positive control: current implementation passes cleanly.
        self.assertEqual(
            INV._find_mac_composer_attachment_violations(controls, surface, renderer, desktop, mac_app),
            [],
        )

        # Mutation 1: regressing to SwiftUI .onDrop(of: [.fileURL]) fails, while a comment mentioning it does not.
        self.assertTrue(
            INV._find_mac_composer_attachment_violations(
                controls + "\n.onDrop(of: [.fileURL], isTargeted: $isDragOver) { _ in true }\n",
                surface,
                renderer,
                desktop,
                mac_app,
            )
        )
        self.assertEqual(
            INV._find_mac_composer_attachment_violations(
                controls + "\n// Never use .onDrop(of: [.fileURL]) here.\n",
                surface,
                renderer,
                desktop,
                mac_app,
            ),
            [],
        )

        # Mutation 2: dropping WKWebView unregisterDraggedTypes or Edit -> Paste hook fails.
        self.assertTrue(
            INV._find_mac_composer_attachment_violations(
                controls,
                surface,
                renderer.replace("unregisterDraggedTypes()", "noop()"),
                desktop,
                mac_app,
            )
        )
        self.assertTrue(
            INV._find_mac_composer_attachment_violations(
                controls,
                surface,
                renderer,
                desktop,
                mac_app.replace("performPasteInKeyWindow()", "false"),
            )
        )

    def test_android_chat_bridge_feature_parity_guard_is_falsifiable(self) -> None:
        chat_js = (ROOT / "Apps/iPhoneApp/Features/Assistant/Rendering/Web/chat.js").read_text(encoding="utf-8")
        bridge_js = (ROOT / "Apps/AndroidApp/app/src/main/assets/chat/android-bridge.js").read_text(encoding="utf-8")
        chat_screen_kt = (ROOT / "Apps/AndroidApp/app/src/main/java/com/momoagent/android/ui/ChatScreen.kt").read_text(encoding="utf-8")

        # Positive control 1: current repo passes cleanly.
        self.assertEqual(INV._find_android_chat_bridge_feature_parity_violations(chat_js, bridge_js, chat_screen_kt), [])

        # Canonical enabled & gated variants so mutations stay falsifiable whether repo enables Android Reply or not.
        js_with_android_reply = chat_js.replace(
            "return !isAndroidPlatform() && hasReplyableProse(part?.text || '');",
            "return hasReplyableProse(part?.text || '');",
            1,
        ).replace(
            "const canShowReply = !isAndroidPlatform() && hasReplyableProse(copyText);",
            "const canShowReply = hasReplyableProse(copyText);",
            1,
        )
        js_gated_off = js_with_android_reply.replace(
            "return hasReplyableProse(part?.text || '');",
            "return !isAndroidPlatform() && hasReplyableProse(part?.text || '');",
            1,
        ).replace(
            "const canShowReply = hasReplyableProse(copyText);",
            "const canShowReply = !isAndroidPlatform() && hasReplyableProse(copyText);",
            1,
        )
        kt_without_reply = chat_screen_kt.replace('"replyToMessage"', '"replyToMessageDisabled"')

        # Mutation 1 (PR #317 Blocking #1, plus multi-line comma case & char literal inside when(type)):
        kt_with_reply = kt_without_reply.replace(
            '"copy" ->',
            '"quoteAlias",\n                "replyToMessage"\n                -> { val q = \'"\'; val b = \'{\'; }\n                "copy" ->',
            1,
        )
        v1 = INV._find_android_chat_bridge_feature_parity_violations(js_gated_off, bridge_js, kt_with_reply)
        self.assertTrue(any("isActionTriggerEligiblePart" in v for v in v1), v1)
        self.assertTrue(any("openReactionPopoverFor" in v for v in v1), v1)

        # Positive control 2: enabling Reply in chat.js alongside ChatScreen.kt handler passes, even with
        # an unrelated !isAndroidPlatform() conditional elsewhere in openReactionPopoverFor.
        js_with_unrelated_platform_check = js_with_android_reply.replace(
            "const canShowReply = hasReplyableProse(copyText);",
            "const canShowReply = hasReplyableProse(copyText);\n    const hoverHint = !isAndroidPlatform();",
            1,
        )
        self.assertEqual(
            INV._find_android_chat_bridge_feature_parity_violations(
                js_with_unrelated_platform_check, bridge_js, kt_with_reply
            ),
            [],
        )

        # Mutation 2 (reverse drift): chat.js enables Reply on Android without a ChatScreen.kt handler.
        v2 = INV._find_android_chat_bridge_feature_parity_violations(js_with_android_reply, bridge_js, kt_without_reply)
        self.assertTrue(any("without a 'replyToMessage' handler" in v for v in v2), v2)

        # Mutation 3: android-bridge.js drops an event that ChatScreen.kt handles.
        bad_bridge = bridge_js.replace("'bubbleRegions'", "'bubbleRegions', 'messageFeedback'", 1)
        v3 = INV._find_android_chat_bridge_feature_parity_violations(chat_js, bad_bridge, chat_screen_kt)
        self.assertTrue(any("messageFeedback" in v and "IGNORED_EVENTS" in v for v in v3), v3)

    def test_gateway_shutdown_hygiene_guard_is_falsifiable(self) -> None:
        gateway_src = (ROOT / "Apps/MacApp/Runtime/superagent_gateway.py").read_text(encoding="utf-8")
        agy_src = (ROOT / "Apps/MacApp/Runtime/backends/agy/gateway.py").read_text(encoding="utf-8")

        # Positive control 1: current repo passes cleanly.
        self.assertEqual(INV._find_gateway_shutdown_hygiene_violations(gateway_src, agy_src), [])

        # Mutation 1: replacing cancellation with `= None` (still referencing attr) fails on SuperAgentGateway.
        v1 = INV._find_gateway_shutdown_hygiene_violations(
            gateway_src.replace(
                "        if self._today_lazy_probe_task is not None and not self._today_lazy_probe_task.done():\n"
                "            self._today_lazy_probe_task.cancel()\n"
                "            with suppress(asyncio.CancelledError, Exception):\n"
                "                await self._today_lazy_probe_task\n",
                "        self._today_lazy_probe_task = None\n",
                1,
            ),
            agy_src,
        )
        self.assertTrue(any("_today_lazy_probe_task" in v for v in v1), v1)

        # Mutation 2: forgetting AgyGateway plural task sets & _active_stops fails.
        v2 = INV._find_gateway_shutdown_hygiene_violations(
            gateway_src,
            agy_src.replace(
                "        for ev in list(self._active_stops.values()):\n            ev.set()\n"
                "        tracked = list(self._chat_tasks | self._handoff_tasks | self._proactive_tasks | self._worker_tasks)\n",
                "        tracked = []\n",
                1,
            ),
        )
        for missing in ("_active_stops", "_chat_tasks", "_handoff_tasks", "_proactive_tasks", "_worker_tasks"):
            self.assertTrue(any(missing in v for v in v2), (missing, v2))

        # Mutation 3 (PR #317 ca4cc212 & lock/ordering bugs): single positive control + derived bad mutations.
        good_bg = """
import asyncio, threading
class SuperAgentGateway:
    def __init__(self):
        self._stopping = False
        self._bg_thread_lock = threading.Lock()
        self._bg_thread_events = set()
    def _bg_thread_call(self, fn, *args, **kwargs):
        done = threading.Event()
        with self._bg_thread_lock:
            if self._stopping:
                return None
            self._bg_thread_events.add(done)
        try:
            return fn(*args, **kwargs)
        finally:
            done.set()
            with self._bg_thread_lock:
                self._bg_thread_events.discard(done)
    async def _loop(self):
        await asyncio.to_thread(self._bg_thread_call, lambda: None)
    async def on_cleanup(self, _):
        with self._bg_thread_lock:
            self._stopping = True
            pending = list(self._bg_thread_events)
        return pending
"""
        self.assertEqual(INV._find_gateway_shutdown_hygiene_violations(good_bg, agy_src), [])

        # 3a: unlocked worker & on_cleanup + missing _stopping guard.
        unlocked_bg = good_bg.replace("with self._bg_thread_lock:", "if True:").replace("if self._stopping:\n                return None\n", "")
        v3a = INV._find_gateway_shutdown_hygiene_violations(unlocked_bg, agy_src)
        self.assertTrue(any("_bg_thread_call" in v and "lock" in v for v in v3a), v3a)
        self.assertTrue(any("_stopping" in v for v in v3a), v3a)
        self.assertTrue(any("on_cleanup" in v and "_bg_thread_events" in v for v in v3a), v3a)

        # 3b: mismatched locks across worker vs on_cleanup.
        mismatched_bg = good_bg.replace("with self._bg_thread_lock:\n            self._stopping = True", "with self._other_lock:\n            self._stopping = True", 1)
        v3b = INV._find_gateway_shutdown_hygiene_violations(mismatched_bg, agy_src)
        self.assertTrue(any("different lock" in v for v in v3b), v3b)

        # 3c: _stopping checked only AFTER fn() (in finally) and set AFTER reading pending in on_cleanup.
        late_stop_bg = good_bg.replace(
            "if self._stopping:\n                return None\n            ", "", 1
        ).replace(
            "self._bg_thread_events.discard(done)", "self._bg_thread_events.discard(done)\n                if self._stopping:\n                    return None", 1
        ).replace(
            "self._stopping = True\n            pending = list(self._bg_thread_events)",
            "pending = list(self._bg_thread_events)\n            self._stopping = True",
            1,
        )
        v3c = INV._find_gateway_shutdown_hygiene_violations(late_stop_bg, agy_src)
        self.assertTrue(any("_bg_thread_call" in v and "_stopping" in v for v in v3c), v3c)
        self.assertTrue(any("on_cleanup" in v and "_stopping" in v for v in v3c), v3c)

    def test_agent_runtime_test_runner_exec_mode_is_falsifiable(self) -> None:
        runner = INV.ROOT / "Tests/Support/run-agent-runtime-tests.py"
        spec = importlib.util.spec_from_file_location("run_agent_runtime_tests_under_test", runner)
        assert spec is not None and spec.loader is not None
        runner_mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(runner_mod)

        for bad_args in (["--exec"], ["--exec", "--"]):
            stderr = io.StringIO()
            with contextlib.redirect_stderr(stderr):
                self.assertEqual(runner_mod.main(bad_args), 2, bad_args)
            self.assertIn("--exec", stderr.getvalue())

        # Force fallback via -S (strips site-packages so aiohttp is absent), scrubbed bytecode env, and cwd != ROOT.
        clean_env = {k: v for k, v in os.environ.items() if k != "PYTHONDONTWRITEBYTECODE"}
        clean_env["MOMO_TEST_PYTHON"] = sys.executable
        with tempfile.TemporaryDirectory() as tmp:
            probe = subprocess.run(
                [
                    sys.executable,
                    "-S",
                    "-B",
                    str(runner),
                    "--exec",
                    "--",
                    "-c",
                    "import aiohttp, os, sys; "
                    "assert os.environ.get('PYTHONDONTWRITEBYTECODE') == '1'; "
                    "assert sys.flags.dont_write_bytecode == 1; "
                    "print(os.path.realpath(os.getcwd()))",
                ],
                cwd=tmp,
                env=clean_env,
                capture_output=True,
                text=True,
            )
        self.assertEqual(probe.returncode, 0, probe.stderr)
        self.assertEqual(probe.stdout.strip(), os.path.realpath(INV.ROOT))

        exit_passthrough = subprocess.run(
            [sys.executable, "-B", str(runner), "--exec", "-c", "import sys; sys.exit(7)"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(exit_passthrough.returncode, 7)

        unittest_catch_help = subprocess.run(
            [sys.executable, "-B", str(runner), "-c", "-h"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(unittest_catch_help.returncode, 0, unittest_catch_help.stderr)
        self.assertIn("unittest", unittest_catch_help.stdout.lower())

    def test_voiceprint_async_rematch_and_per_source_txn_checker_is_falsifiable(self) -> None:
        ctx_store = (INV.ROOT / "Apps/MacApp/Context/context_store.py").read_text(encoding="utf-8")
        vp_store = (INV.ROOT / "Apps/MacApp/Context/voiceprint_store.py").read_text(encoding="utf-8")
        ctx_server = (INV.ROOT / "Apps/MacApp/Context/context_server.py").read_text(encoding="utf-8")
        desktop_model = (INV.ROOT / "Apps/MacApp/Desktop/DesktopModel.swift").read_text(encoding="utf-8")
        desktop_audio = (INV.ROOT / "Apps/MacApp/Desktop/DesktopAudioPlayer.swift").read_text(encoding="utf-8")
        desktop_vp = (INV.ROOT / "Apps/MacApp/Desktop/DesktopVoiceprints.swift").read_text(encoding="utf-8")
        iphone_menu = (INV.ROOT / "Apps/iPhoneApp/Features/RecordingDetail/SpeakerFeedbackMenu.swift").read_text(encoding="utf-8")
        iphone_vp = (INV.ROOT / "Apps/iPhoneApp/Features/Settings/SpeakerProfilesView.swift").read_text(encoding="utf-8")

        def _run(**overrides):
            args = dict(
                context_store_py=ctx_store,
                voiceprint_store_py=vp_store,
                context_server_py=ctx_server,
                desktop_model_swift=desktop_model,
                desktop_audio_player_swift=desktop_audio,
                desktop_voiceprints_swift=desktop_vp,
                iphone_speaker_menu_swift=iphone_menu,
                iphone_speaker_profiles_swift=iphone_vp,
            )
            args.update(overrides)
            return INV._find_voiceprint_async_rematch_and_per_source_txn_violations(**args)

        # Baseline repo must pass cleanly.
        self.assertEqual(_run(), [])

        # Mutation 1: monolithic outer write transaction wrapping `for source_id` (even nested in try) must fail.
        bad_store = """
class ContextStore:
    def refresh_mac_source_speakers(self, source_ids):
        with self.write():
            try:
                for source_id in sorted(set(source_ids)):
                    pass
            finally:
                pass
        return 0
"""
        v1 = _run(context_store_py=bad_store)
        self.assertTrue(any("refresh_mac_source_speakers" in v for v in v1), v1)

        # Mutation 2: monolithic outer write transaction in VoiceprintStore.rematch_history must fail.
        bad_vp = """
class VoiceprintStore:
    def rematch_history(self):
        with self.store.write():
            for src_id in ordered_sources:
                pass
"""
        v2 = _run(voiceprint_store_py=bad_vp)
        self.assertTrue(any("rematch_history" in v for v in v2), v2)

        # Mutation 3: dropping `asyncRematch:` or passing `asyncRematch: false` must fail.
        v3 = _run(desktop_audio_player_swift=desktop_audio.replace("asyncRematch: enrollVoiceprint,", ""))
        self.assertTrue(any("DesktopAudioPlayer.swift" in v and "asyncRematch" in v for v in v3), v3)
        v3b = _run(desktop_audio_player_swift=desktop_audio.replace("asyncRematch: enrollVoiceprint,", "asyncRematch: false,"))
        self.assertTrue(any("DesktopAudioPlayer.swift" in v and "asyncRematch" in v for v in v3b), v3b)

        # Mutation 4: re-introducing blocking `await self.loadContext(silent: true)` in DesktopModel must fail.
        bad_model = desktop_model.replace(
            "Task { [weak self] in await self?.loadContext(silent: true) }",
            "await self.loadContext(silent: true)",
        )
        v4 = _run(desktop_model_swift=bad_model)
        self.assertTrue(any("DesktopModel.swift" in v and "loadContext" in v for v in v4), v4)

    def test_sqlite_cached_per_connection_pragma_checker_is_falsifiable(self) -> None:
        self.assertEqual(INV._find_sqlite_cached_per_connection_pragma_violations(ROOT / "Apps/MacApp"), [])

        with tempfile.TemporaryDirectory() as tmp:
            macapp = Path(tmp) / "MacApp"
            ctx_dir = macapp / "Context"
            ctx_dir.mkdir(parents=True)
            probe = ctx_dir / "probe_store.py"

            def _check(code: str) -> list[str]:
                probe.write_text(code, encoding="utf-8")
                return INV._find_sqlite_cached_per_connection_pragma_violations(macapp)

            # Positive controls: PRAGMAs on every connection outside schema guard, and nested def inside cached path.
            self.assertEqual(
                _check(
                    """
import sqlite3
_SCHEMA_READY_KEYS = set()

class GoodStore:
    def _connect(self, path):
        conn = sqlite3.connect(path)
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("PRAGMA synchronous=NORMAL")
        conn.execute("PRAGMA busy_timeout=5000")
        conn.execute("PRAGMA foreign_keys=ON")
        if path not in _SCHEMA_READY_KEYS:
            self._init_schema(conn)
            _SCHEMA_READY_KEYS.add(path)
        return conn

    def _init_schema(self, conn):
        conn.execute("PRAGMA journal_mode=WAL")
        conn.executescript("CREATE TABLE IF NOT EXISTS t(id INTEGER PRIMARY KEY);")

def nested_def_ok(conn, key, lock):
    if key in _SCHEMA_READY_KEYS:
        return
    with lock:
        def helper(c):
            c.execute("PRAGMA query_only=ON")
"""
                ),
                [],
            )

            # Negative probes: schema-init helpers (including suffix), guard body/else, lock-wrapped early return, f-string & call form.
            bad_cases = [
                ("PRAGMA synchronous", 'class S:\n    def _init_schema(self, conn):\n        conn.execute("PRAGMA synchronous=NORMAL")\n'),
                ("PRAGMA synchronous", 'def _init_schema_locked(conn):\n    conn.execute("PRAGMA main.synchronous=NORMAL")\n'),
                ("PRAGMA busy_timeout", 'def f(conn, key):\n    if key not in _SCHEMA_READY_PATHS:\n        conn.execute(f"PRAGMA busy_timeout={5000}")\n'),
                ("PRAGMA busy_timeout", 'def f(conn, key):\n    if key in _SCHEMA_READY_PATHS:\n        pass\n    else:\n        conn.execute("PRAGMA busy_timeout(5000)")\n'),
                ("PRAGMA foreign_keys", 'def f(conn, key, lock):\n    with lock:\n        if key in _SCHEMA_READY_PATHS:\n            return\n    conn.execute("PRAGMA foreign_keys=ON")\n'),
                ("PRAGMA synchronous", 'def f(conn, key):\n    if key not in _SCHEMA_READY_PATHS:\n        pass\n    else:\n        return\n    conn.execute("PRAGMA synchronous=NORMAL")\n'),
            ]
            for expected, code in bad_cases:
                violations = _check(code)
                self.assertTrue(any(expected in v for v in violations), (expected, violations))

            v_syntax = _check("def broken(:\n")
            self.assertTrue(any("probe_store.py" in v and "syntax error" in v for v in v_syntax), v_syntax)

    def test_python_module_all_export_checker_is_falsifiable(self) -> None:
        self.assertEqual(INV._find_python_module_all_export_violations(ROOT / "Apps/MacApp"), [])

        with tempfile.TemporaryDirectory() as tmp:
            macapp = Path(tmp) / "MacApp"
            pkg_dir = macapp / "Runtime" / "sample_pkg"
            pkg_dir.mkdir(parents=True)

            # Positive controls: synced __all__, guarded __getattr__, dynamic += __all__, and relative star import.
            (pkg_dir / "policies.py").write_text('A = 1\nB = 2\n__all__ = ["A", "B"]\n', encoding="utf-8")
            (pkg_dir / "dyn.py").write_text('X = 1\n__all__ = ["X"]\n__all__ += extra_exports()\n', encoding="utf-8")
            (pkg_dir / "__init__.py").write_text(
                'from .policies import *\nfrom .dyn import X\n'
                'def __getattr__(name):\n    if name in ("LazyOne",):\n        return 1\n    raise AttributeError(name)\n'
                '__all__ = ["A", "B", "X", "LazyOne"]\n',
                encoding="utf-8",
            )
            self.assertEqual(INV._find_python_module_all_export_violations(macapp), [])

            # Mutation 1: typo in __all__ is caught even when __getattr__ has literal guards.
            (pkg_dir / "__init__.py").write_text(
                'from .policies import A, B\n'
                'def __getattr__(name):\n    if name in ("LazyOne",):\n        return 1\n    raise AttributeError(name)\n'
                '__all__ = ["A", "B", "LazyOne", "TYPO_GHOST"]\n',
                encoding="utf-8",
            )
            v_typo = INV._find_python_module_all_export_violations(macapp)
            self.assertTrue(any("TYPO_GHOST" in v for v in v_typo), v_typo)

            # Mutation 2: submodule __all__ omits re-exported symbol (PR #520 shape), plus TYPE_CHECKING-only export & non-string literal.
            (pkg_dir / "__init__.py").write_text('from .policies import A, B\n__all__ = ["A", "B"]\n', encoding="utf-8")
            (pkg_dir / "policies.py").write_text(
                'from typing import TYPE_CHECKING\nA = 1\nB = 2\n'
                'if TYPE_CHECKING:\n    from .dyn import OnlyType\n'
                '__all__ = ["A", "OnlyType"]\n',
                encoding="utf-8",
            )
            v_sub = INV._find_python_module_all_export_violations(macapp)
            self.assertTrue(any("`B`" in v and "policies.py:__all__" in v for v in v_sub), v_sub)
            self.assertTrue(any("OnlyType" in v for v in v_sub), v_sub)

            # Mutation 3: non-string literal entry and duplicate entry in __all__ fail explicitly.
            (pkg_dir / "policies.py").write_text('A = 1\nB = 2\n__all__ = ["A", B]\n', encoding="utf-8")
            v_non_str = INV._find_python_module_all_export_violations(macapp)
            self.assertTrue(any("non-string" in v for v in v_non_str), v_non_str)

            (pkg_dir / "policies.py").write_text('A = 1\nB = 2\n__all__ = ["A", "B", "A"]\n', encoding="utf-8")
            v_dup = INV._find_python_module_all_export_violations(macapp)
            self.assertTrue(any("duplicate" in v and "A" in v for v in v_dup), v_dup)

            (pkg_dir / "broken_syntax.py").write_text("def broken(:\n", encoding="utf-8")
            v_syntax = INV._find_python_module_all_export_violations(macapp)
            self.assertTrue(any("broken_syntax.py" in v and "syntax error" in v for v in v_syntax), v_syntax)

    def test_superagent_upstream_manifest_checker_is_falsifiable(self) -> None:
        real_manifest = (ROOT / "Vendor/SuperAgent.UPSTREAM.json").read_text(encoding="utf-8")
        self.assertEqual(INV._find_superagent_upstream_manifest_violations(real_manifest), [])

        for bad_json, expected in (
            ("{broken", "invalid JSON"),
            ('{"local_patches": []}', "non-empty"),
            ('{"local_patches": [{"file": "src/a.ts", "reason": "   "}]}', "reason"),
            ('{"local_patches": [{"file": 123, "reason": true}]}', "file"),
        ):
            violations = INV._find_superagent_upstream_manifest_violations(bad_json)
            self.assertTrue(any(expected in v for v in violations), (bad_json, violations))

    def test_direct_capture_safety_guard_is_falsifiable(self) -> None:
        route_src = (ROOT / "Apps/iPhoneApp/Platform/EarphoneAudioRoute.swift").read_text(encoding="utf-8")
        runtime_src = (ROOT / "Apps/iPhoneApp/Application/EarphoneCapture/EarphoneCaptureRuntime.swift").read_text(encoding="utf-8")
        inbox_src = (ROOT / "Apps/Shared/ControlInbox.swift").read_text(encoding="utf-8")
        lease_src = (ROOT / "Packages/MoMoAgentKit/Sources/MoMoContracts/Transfer/CaptureLease.swift").read_text(encoding="utf-8")
        rec_status_src = (ROOT / "Packages/MoMoAgentKit/Sources/MoMoRecording/Ledger/RecordingStatus.swift").read_text(encoding="utf-8")
        phone_rt_src = (ROOT / "Apps/iPhoneApp/Bootstrap/PhoneRuntime.swift").read_text(encoding="utf-8")

        def run(
            route: str = route_src,
            runtime: str = runtime_src,
            inbox: str = inbox_src,
            lease: str = lease_src,
            rec_status: str = rec_status_src,
            phone_rt: str = phone_rt_src,
        ) -> list[str]:
            return INV._find_direct_capture_safety_violations(route, runtime, inbox, lease, rec_status, phone_rt)

        self.assertEqual(run(), [])

        # Mutation 1: dropping mediaServicesReset() sync gate call fails.
        m1 = route_src.replace("gate.mediaServicesReset()", "gate.setExpected(.none, matched: false)", 1)
        self.assertTrue(any("EarphoneInputGate" in v for v in run(route=m1)))

        # Mutation 2: moving CaptureSpool.recover after recoverInterruptedEpochs fails.
        m2 = runtime_src.replace(
            "_ = try await CaptureSpool.recover(directory: encoderDirectory, store: store)\n            _ = try await store.recoverInterruptedEpochs()",
            "_ = try await store.recoverInterruptedEpochs()\n            _ = try await CaptureSpool.recover(directory: encoderDirectory, store: store)",
            1,
        )
        self.assertTrue(any("CaptureSpool.recover" in v for v in run(runtime=m2)))

        # Mutation 3: reintroducing legacy .stopCapture into ControlInbox fails.
        m3 = inbox_src.replace("case .deleteSession, .deleteApplied:", "case .deleteSession, .deleteApplied, .stopCapture:", 1)
        self.assertTrue(any("ControlInbox.swift" in v for v in run(inbox=m3)))

        # Mutation 4: flipping CaptureLease watch tie-break fails.
        m4 = lease_src.replace("return writer == .watch", "return writer == .phone", 1)
        self.assertTrue(any("CaptureLease.swift" in v for v in run(lease=m4)))

        # Mutation 5: dropping captureLease from RecordingStore.coldStatus fails.
        m5 = rec_status_src.replace("captureLease: try captureLease()", "audioBatchVersion: 1", 1)
        self.assertTrue(any("coldStatus" in v for v in run(rec_status=m5)))

        # Mutation 6: committing phone claim before makeBeforeBreakStartPhone in select(_:) fails.
        m6 = runtime_src.replace(
            "let priorWatch = currentWatchObservation?()\n            guard await makeBeforeBreakStartPhone(generation: generation) else {",
            "let _ = settings.commitPhoneCaptureClaim()\n            let priorWatch = currentWatchObservation?()\n            guard await makeBeforeBreakStartPhone(generation: generation) else {",
            1,
        )
        self.assertTrue(any("makeBeforeBreakStartPhone" in v for v in run(runtime=m6)))

        # Mutation 7: skipping waitForInitialWatchContext before earphone?.foreground() fails.
        m7 = phone_rt_src.replace("await receiver.waitForInitialWatchContext(timeout: .milliseconds(500))", "", 1)
        self.assertTrue(any("waitForInitialWatchContext" in v for v in run(phone_rt=m7)))

    def test_custom_notification_sound_guard_is_falsifiable(self) -> None:
        caf_path = ROOT / "Apps/iPhoneApp/Resources/momo_notify.caf"
        yml_src = (ROOT / "project.yml").read_text(encoding="utf-8")
        pbx_src = (ROOT / "MoMoAgent.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
        desktop_src = (ROOT / "Apps/MacApp/Desktop/DesktopNotifications.swift").read_text(encoding="utf-8")
        py_gw_src = (ROOT / "Services/NotificationGateway/gateway.py").read_text(encoding="utf-8")
        cf_gw_src = (ROOT / "Services/NotificationGateway/cloudflare/worker.js").read_text(encoding="utf-8")

        def run(
            caf: Path = caf_path,
            yml: str = yml_src,
            pbx: str = pbx_src,
            desktop: str = desktop_src,
            py_gw: str = py_gw_src,
            cf_gw: str = cf_gw_src,
        ) -> list[str]:
            return INV._find_custom_notification_sound_violations(caf, yml, pbx, desktop, py_gw, cf_gw)

        self.assertEqual(run(), [])

        # Mutation 1: missing, bad-magic, or oversized (> 512 KB) .caf fails.
        with tempfile.TemporaryDirectory() as tmp:
            bad_caf = Path(tmp) / "momo_notify.caf"
            self.assertTrue(any("Core Audio (.caf)" in v for v in run(caf=bad_caf)))
            bad_caf.write_bytes(b"RIFF" + b"\x00" * 64)
            self.assertTrue(any("Core Audio (.caf)" in v for v in run(caf=bad_caf)))
            bad_caf.write_bytes(b"caff" + b"\x00" * (512 * 1024))
            self.assertTrue(any("Core Audio (.caf)" in v for v in run(caf=bad_caf)))

        # Mutation 2: iOS or Mac bundle omission (including commented-out Mac entry) fails.
        m_mac_commented = yml_src.replace(
            "- path: Apps/iPhoneApp/Resources/momo_notify.caf",
            "# - path: Apps/iPhoneApp/Resources/momo_notify.caf",
            1,
        )
        self.assertTrue(any("MoMoAgentMac" in v for v in run(yml=m_mac_commented)))
        m_ios_pbx = pbx_src.replace("A8F1B2C3D4E5F60718293A4B /* momo_notify.caf in Resources */,\n", "", 1)
        self.assertTrue(any("MoMoAgent (iOS)" in v for v in run(pbx=m_ios_pbx)))

        # Mutation 3: leaking momo_notify.caf into MoMoAgentWatch (project.yml) or MoMoAgentWatchWidget (pbxproj) fails.
        m_watch_yml = yml_src.replace(
            "  MoMoAgentWatch:\n    type: application\n    platform: watchOS\n    sources:\n",
            "  MoMoAgentWatch:\n    type: application\n    platform: watchOS\n    sources:\n      - path: Apps/iPhoneApp/Resources/momo_notify.caf\n",
            1,
        )
        self.assertTrue(any("MoMoAgentWatch must NOT bundle" in v for v in run(yml=m_watch_yml)))
        m_widget_pbx = pbx_src.replace(
            "488B230126FA44A9F8524C72 /* Localizable.xcstrings in Resources */,",
            "488B230126FA44A9F8524C72 /* Localizable.xcstrings in Resources */,\n\t\t\t\tA8F1B2C3D4E5F60718293A4B /* momo_notify.caf in Resources */,",
            1,
        )
        self.assertTrue(any("MoMoAgentWatchWidget must NOT bundle" in v for v in run(pbx=m_widget_pbx)))

        # Mutation 4: Swift call-site drop (declaration still present), Python gateway drift/SyntaxError, and JS drift/commenting fail.
        m_swift_uncall = desktop_src.replace("content.sound = resolveNotificationSound(in: bundle)", "content.sound = .default", 1)
        self.assertTrue(any("must stay aligned" in v for v in run(desktop=m_swift_uncall)))

        # Python formatting variance stays green; sound drift and SyntaxError fail closed.
        py_reformatted = py_gw_src.replace("NOTIFICATION_SOUND = 'momo_notify.caf'", 'NOTIFICATION_SOUND = "momo_notify.caf"', 1).replace(
            "'sound':NOTIFICATION_SOUND", '"sound": NOTIFICATION_SOUND', 1
        )
        self.assertEqual(run(py_gw=py_reformatted), [])
        m_py_drift = py_gw_src.replace("'sound':NOTIFICATION_SOUND", "'sound': 'default'", 1)
        self.assertTrue(any("must stay aligned" in v for v in run(py_gw=m_py_drift)))
        self.assertTrue(any("failed to parse Python AST" in v for v in run(py_gw="def broken(:\n")))

        m_cf_drift = cf_gw_src.replace('const NOTIFICATION_SOUND = "momo_notify.caf";', 'const NOTIFICATION_SOUND = "default";', 1)
        self.assertTrue(any("must stay aligned" in v for v in run(cf_gw=m_cf_drift)))
        m_cf_commented = cf_gw_src.replace('const NOTIFICATION_SOUND = "momo_notify.caf";', '// const NOTIFICATION_SOUND = "momo_notify.caf";', 1)
        self.assertTrue(any("must stay aligned" in v for v in run(cf_gw=m_cf_commented)))

    def test_remote_route_allowlist_and_prefix_observability_guard_is_falsifiable(self) -> None:
        swift_client_root = ROOT / "Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient"
        swift_sources = {
            p.name: p.read_text(encoding="utf-8")
            for p in sorted(swift_client_root.glob("*.swift"))
        }
        android_api_src = (ROOT / "Apps/AndroidApp/app/src/main/java/com/momoagent/android/data/AgentApi.kt").read_text(
            encoding="utf-8"
        )
        rtc_src = (ROOT / "Apps/MacApp/Access/rtc_transport.py").read_text(encoding="utf-8")
        access_src = (ROOT / "Apps/MacApp/Access/access_server.py").read_text(encoding="utf-8")
        diag_src = (ROOT / "Apps/ClientUI/Network/TailnetDiagnostics.swift").read_text(encoding="utf-8")

        def run(
            swift: dict[str, str] = swift_sources,
            android: str = android_api_src,
            rtc: str = rtc_src,
            access: str = access_src,
            diag: str = diag_src,
        ) -> list[str]:
            return INV._find_remote_route_allowlist_and_prefix_observability_violations(
                swift, android, rtc, access, diag
            )

        self.assertEqual(run(), [])

        # Mutation 1: adding an unpermitted Swift route fails immediately.
        mut_swift = dict(swift_sources)
        mut_swift["SharedConversation.swift"] = swift_sources["SharedConversation.swift"].replace(
            'path: ["momo", "v1", "conversation", "work", id, "cancel"], method: "POST"',
            'path: ["momo", "v1", "conversation", "work", id, "unlisted-action"], method: "POST"',
            1,
        )
        self.assertTrue(any("/momo/v1/conversation/work/sample-id-1/unlisted-action" in v for v in run(swift=mut_swift)))

        # Mutation 2: adding an unpermitted Android route in AgentApi.kt fails immediately.
        mut_android = android_api_src.replace(
            'fullUrl = join(connection.baseURL, "momo/v1/conversation/work/${encodeSegment(workID)}/cancel")',
            'fullUrl = join(connection.baseURL, "momo/v1/conversation/work/${encodeSegment(workID)}/unlisted-action")',
            1,
        )
        self.assertTrue(any("Android client route POST /momo/v1/conversation/work/10/unlisted-action" in v for v in run(android=mut_android)))

        # Mutation 3: removing `retry` or `message` from rtc_transport.py fails on existing Swift callers.
        mut_rtc = rtc_src.replace("cancel|report-retry|retry|dismiss-attention|dismiss|restore|message", "cancel|report-retry", 1)
        rtc_violations = run(rtc=mut_rtc)
        self.assertTrue(any("/momo/v1/conversation/work/sample-id-1/retry" in v for v in rtc_violations))
        self.assertTrue(any("/momo/v1/conversation/work/sample-id-1/message" in v for v in rtc_violations))

        # Mutation 4: SyntaxError in rtc_transport.py or access_server.py fails closed.
        self.assertTrue(any("failed to parse Python AST" in v for v in run(rtc="def broken(:\n")))
        self.assertTrue(any("failed to parse Python AST" in v for v in run(access="def broken(:\n")))

        # Mutation 5: one-sided dynamic prefix drop or dynamic reassignment in access_server.py / TailnetDiagnostics.swift fails.
        access_prefixes = INV._ast_extract_module_string_sets(ast.parse(access_src), {"_LOGGED_PREFIXES"})["_LOGGED_PREFIXES"]
        assert access_prefixes is not None
        self.assertGreaterEqual(len(access_prefixes), 4)
        dropped_prefix = sorted(access_prefixes)[0]
        mut_access = f"{access_src}\n_LOGGED_PREFIXES = {tuple(sorted(access_prefixes - {dropped_prefix}))!r}\n"
        mut_access_violations = run(access=mut_access)
        self.assertTrue(
            any("Dynamic prefix observability mismatch" in v and dropped_prefix in v for v in mut_access_violations),
            f"unexpected violations: {mut_access_violations}",
        )
        mut_access_dyn = access_src + "\n_LOGGED_PREFIXES = tuple(extra_prefixes)\n"
        self.assertTrue(any("dynamically reassigned _LOGGED_PREFIXES" in v for v in run(access=mut_access_dyn)))
        mut_diag = diag_src.replace('if p.hasPrefix("/momo/v1/conversation/work/") { return "work-action" }', "", 1)
        self.assertTrue(any("Dynamic prefix observability mismatch" in v for v in run(diag=mut_diag)))

        # Mutation 6: Swift ternary path (`approval`/`clarify`), ternary method (`POST /mode`), and dynamic `todoAction` are enforced.
        mut_swift_ternary = dict(swift_sources)
        mut_swift_ternary["SharedConversation.swift"] = swift_sources["SharedConversation.swift"].replace(
            'isApproval ? "approval" : "clarify"', 'isApproval ? "approval" : "bogus-clarify"', 1
        )
        self.assertTrue(any("/v1/runs/sample-id-1/bogus-clarify" in v for v in run(swift=mut_swift_ternary)))
        mut_rtc_no_post_mode = f"{rtc_src}\n_CONV_POST = {{p for p in _CONV_POST if p != '/mode'}}\n"
        self.assertTrue(any("Swift client route POST /momo/v1/conversation/mode" in v for v in run(rtc=mut_rtc_no_post_mode)))
        mut_swift_todo = dict(swift_sources)
        mut_swift_todo["InterestReadingClient.swift"] = swift_sources["InterestReadingClient.swift"].replace(
            'todoAction("confirm"', 'todoAction("bogus-todo"', 1
        )
        self.assertTrue(any("/momo/v1/briefing/todos/bogus-todo" in v for v in run(swift=mut_swift_todo)))

        # Mutation 7: Android `postOperation`, positional `executeJson`, and local-var `val url = join(...)` are enforced.
        mut_android_post_op = android_api_src.replace(
            '"momo/v1/conversation/choices/respond"', '"momo/v1/conversation/choices/bogus"', 1
        )
        self.assertTrue(any("Android client route POST /momo/v1/conversation/choices/bogus" in v for v in run(android=mut_android_post_op)))
        mut_android_pos = android_api_src.replace(
            '"momo/v1/memories/learned-preferences"', '"momo/v1/memories/learned-bogus"', 1
        )
        self.assertTrue(any("Android client route GET /momo/v1/memories/learned-bogus" in v for v in run(android=mut_android_pos)))
        mut_android_local = android_api_src.replace(
            '"momo/v1/conversation/subscribe?after=$after&domains=1"', '"momo/v1/conversation/subscribe-bogus?after=$after"', 1
        )
        self.assertTrue(any("Android client route GET /momo/v1/conversation/subscribe-bogus" in v for v in run(android=mut_android_local)))

    def test_summary_icon_whitelist_parity_guard_is_falsifiable(self) -> None:
        rec_src = (ROOT / "Apps/MacApp/Context/recording_summary.py").read_text(encoding="utf-8")
        swift_src = (ROOT / "Apps/ClientUI/TranscriptComponents.swift").read_text(encoding="utf-8")

        self.assertEqual(INV._find_summary_icon_whitelist_parity_violations(rec_src, swift_src), [])

        # Mutation 1: Python/Swift drift fails immediately.
        mut_swift = swift_src.replace('"cup.and.saucer"', '"mug"', 1)
        drift = INV._find_summary_icon_whitelist_parity_violations(rec_src, mut_swift)
        self.assertTrue(any("mismatch" in v for v in drift), f"unexpected violations: {drift}")

        # Mutation 2: Re-introducing `sparkles` or `figure.*` in both files still fails the forbidden-symbol guard.
        mut_py_spark = rec_src.replace('"bag"', '"sparkles"', 1)
        mut_sw_spark = swift_src.replace('"bag"', '"sparkles"', 1)
        spark_violations = INV._find_summary_icon_whitelist_parity_violations(mut_py_spark, mut_sw_spark)
        self.assertTrue(any("sparkles" in v for v in spark_violations), f"unexpected violations: {spark_violations}")

        mut_py_fig = rec_src.replace('"mountain.2"', '"figure.walk"', 1)
        mut_sw_fig = swift_src.replace('"mountain.2"', '"figure.walk"', 1)
        fig_violations = INV._find_summary_icon_whitelist_parity_violations(mut_py_fig, mut_sw_fig)
        self.assertTrue(any("figure.walk" in v for v in fig_violations), f"unexpected violations: {fig_violations}")

        # Mutation 3: Dropping `bubble.left` fallback fails.
        mut_py_no_fb = rec_src.replace('"bubble.left"', '"text.bubble"')
        mut_sw_no_fb = swift_src.replace('"bubble.left"', '"text.bubble"')
        fb_violations = INV._find_summary_icon_whitelist_parity_violations(mut_py_no_fb, mut_sw_no_fb)
        self.assertTrue(any("bubble.left" in v for v in fb_violations), f"unexpected violations: {fb_violations}")

        # Mutation 4: SyntaxError fails closed.
        self.assertTrue(
            any("syntax error" in v for v in INV._find_summary_icon_whitelist_parity_violations("def broken(:", swift_src))
        )


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Fast static architecture guardrail checks derived from CODING_STANDARDS.md.

Runs in <100ms with zero external dependencies. Intended for local verification and CI.
"""
from __future__ import annotations

import ast
from collections import Counter
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import textwrap
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
FAILURES: list[str] = []


def read(rel: str) -> str:
    path = ROOT / rel
    if not path.exists():
        FAILURES.append(f"Missing expected file: {rel}")
        return ""
    return path.read_text(encoding="utf-8")


_CHAR_LITERAL_RE = re.compile(r"'(?:\\u[0-9a-fA-F]{4}|\\.|[^'\\\n])'")


def _skip_c_string_or_char(source: str, idx: int) -> int:
    """If `source[idx]` begins a raw `\"\"\"...\"\"\"`, `\"...\"`, or char `'...'` literal, return index after it; else `idx`."""
    n = len(source)
    if source.startswith('"""', idx):
        end = source.find('"""', idx + 3)
        return n if end == -1 else end + 3
    if source[idx] == '"':
        i = idx + 1
        while i < n:
            if source[i] == "\\":
                i += 2
                continue
            if source[i] == '"':
                return i + 1
            i += 1
        return n
    if source[idx] == "'":
        m = _CHAR_LITERAL_RE.match(source, idx)
        if m:
            return m.end()
    return idx


def _extract_brace_block(source: str, open_brace_idx: int) -> tuple[str, int] | None:
    """Return `(block_text, close_brace_idx)` starting at `{`, skipping comments and string/char literals."""
    if open_brace_idx < 0 or open_brace_idx >= len(source) or source[open_brace_idx] != "{":
        return None
    depth = 0
    i = open_brace_idx
    n = len(source)
    while i < n:
        ch = source[i]
        if ch == "/" and i + 1 < n and source[i + 1] == "/":
            nl = source.find("\n", i + 2)
            i = n if nl == -1 else nl + 1
            continue
        if ch == "/" and i + 1 < n and source[i + 1] == "*":
            end = source.find("*/", i + 2)
            i = n if end == -1 else end + 2
            continue
        if ch in "\"'":
            nxt = _skip_c_string_or_char(source, i)
            if nxt != i:
                i = nxt
                continue
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return source[open_brace_idx : i + 1], i
        i += 1
    return None


def _phone_notifications_open_restores_final_target(source: str) -> bool:
    """Verify PhoneNotifications.open(_:) restores route.pending for kind == \"final\" taps too."""
    open_match = re.search(r"\bfunc\s+open\s*\([^)]*\)\s*\{", source)
    if not open_match:
        return False
    extracted = _extract_brace_block(source, open_match.end() - 1)
    if not extracted:
        return False
    open_body, _ = extracted
    final_match = re.search(r'\bif\s+[^\n{]*target\.kind\s*==\s*"final"[^\n{]*\{', open_body)
    if not final_match:
        return "restoreTarget()" in open_body
    final_extracted = _extract_brace_block(open_body, final_match.end() - 1)
    if not final_extracted:
        return False
    final_branch, final_end = final_extracted
    rest = open_body[final_end + 1 :]
    else_match = re.match(r"\s*else\s*\{", rest)
    if not else_match:
        return "restoreTarget()" in open_body
    else_extracted = _extract_brace_block(rest, else_match.end() - 1)
    if not else_extracted:
        return False
    _, else_end = else_extracted
    after_if_else = rest[else_end + 1 :]
    return "restoreTarget()" in final_branch or "restoreTarget()" in after_if_else


def _find_notification_focus_unguarded_violations(source: str, rel_path: str) -> list[str]:
    """Require `focusNotification` in chat.js to pass `guardEntry = true` to `showMessage(...)`."""
    match = re.search(r"\bfunction\s+focusNotification\s*\([^)]*\)\s*\{", source)
    if not match:
        return [f"{rel_path}: missing focusNotification(...) function"]
    extracted = _extract_brace_block(source, match.end() - 1)
    if not extracted:
        return [f"{rel_path}: unterminated focusNotification(...) body"]
    body, _ = extracted
    if not re.search(r"\bshowMessage\s*\([^,\n)]+,\s*true\s*\)", body):
        return [
            f"{rel_path}: focusNotification must call showMessage(target.messageID, true) "
            "so cold/late WebKit layout and native syncEntryScroll never clamp notification targets off-screen"
        ]
    return []


def _find_android_cleartext_guard_violations(network_security_xml: str, agent_api_kt: str) -> list[str]:
    """Require network-level cleartext guard + disabled redirects if Release XML allows cleartext."""
    try:
        root = ET.fromstring(network_security_xml)
    except ET.ParseError as exc:
        return [f"network_security_config.xml: invalid XML ({exc})"]
    base_cfg = root.find("base-config")
    cleartext_permitted = (
        base_cfg is not None
        and base_cfg.attrib.get("cleartextTrafficPermitted", "false").lower() == "true"
    )
    if not cleartext_permitted:
        return []
    violations: list[str] = []
    if ".addNetworkInterceptor(" not in agent_api_kt:
        violations.append(
            "AgentApi.kt: Release network_security_config.xml permits cleartext at base-config, "
            "so cleartext guard must be registered via .addNetworkInterceptor(...) (not application-level .addInterceptor)"
        )
    if ".followRedirects(false)" not in agent_api_kt or ".followSslRedirects(false)" not in agent_api_kt:
        violations.append(
            "AgentApi.kt: Release network_security_config.xml permits cleartext at base-config, "
            "so OkHttpClient must disable .followRedirects(false) and .followSslRedirects(false) to prevent HTTPS->HTTP downgrade"
        )
    return violations


_ANDROID_PRINTF_RE = re.compile(
    r"%(?:(\d+)\$)?[-+#0 ,(]*\d*(?:\.\d+)?([tT](?=[A-Za-z])|[bBhHsScCdoxXeEfgGaA])"
)
_APPLE_PRINTF_RE = re.compile(
    r"%(?:(\d+)\$)?[-+#0 ']*\d*(?:\.\d+)?((?:ll|l|hh|h|z|j|t)?[@dDiuUxXoOfeEgGcCsSpaAF])"
)


def _extract_indexed_printf_specs(
    text: str,
    pattern: re.Pattern[str],
) -> tuple[dict[int, str] | None, str | None]:
    """Return `{arg_index: conversion_spec}` so sequential swaps fail and positional reorders pass."""
    matches = [
        (int(m.group(1)) if m.group(1) else None, m.group(2))
        for m in pattern.finditer(text.replace("%%", ""))
    ]
    if not matches:
        return {}, None
    has_pos = any(pos is not None for pos, _ in matches)
    has_seq = any(pos is None for pos, _ in matches)
    if has_pos and has_seq:
        return None, "mixed positional and sequential placeholders"
    specs: dict[int, str] = {}
    if has_pos:
        for pos, spec in matches:
            assert pos is not None
            if pos < 1:
                return None, f"invalid positional index %{pos}$"
            if pos in specs and specs[pos] != spec:
                return None, f"conflicting specifier for %{pos}$ ({specs[pos]} vs {spec})"
            specs[pos] = spec
    else:
        for idx, (_, spec) in enumerate(matches, start=1):
            specs[idx] = spec
    return specs, None


def _find_android_strings_violations(res_root: Path) -> list[str]:
    """Validate XML integrity, duplicate keys, non-empty values, locale parity, indexed printf placeholders, and unquoted edge whitespace."""
    base_path = res_root / "values/strings.xml"
    if not base_path.is_file():
        return [f"Missing Android base strings file: {base_path}"]
    violations: list[str] = []

    def _parse(path: Path) -> dict[str, tuple[dict[int, str] | None, str | None, bool]] | None:
        rel = str(path.relative_to(res_root.parent))
        try:
            tree = ET.parse(path)
        except ET.ParseError as exc:
            violations.append(f"{rel}: invalid XML ({exc})")
            return None
        entries: dict[str, tuple[dict[int, str] | None, str | None, bool]] = {}
        empty_vals: list[str] = []
        for elem in tree.getroot().findall("string"):
            name = elem.attrib.get("name", "")
            if not name:
                violations.append(f"{rel}: <string> missing name attribute")
                continue
            if name in entries:
                violations.append(f"{rel}: duplicate string key '{name}'")
            text = "".join(elem.itertext())
            if text == "":
                empty_vals.append(name)
            elif text[0].isspace() or text[-1].isspace():
                violations.append(f"{rel}: key '{name}' has unquoted leading/trailing whitespace stripped by AAPT2")
            formatted = elem.attrib.get("formatted", "true").lower() != "false"
            translatable = elem.attrib.get("translatable", "true").lower() != "false"
            specs, spec_err = (
                _extract_indexed_printf_specs(text, _ANDROID_PRINTF_RE) if formatted else ({}, None)
            )
            if spec_err:
                violations.append(f"{rel}: key '{name}' has invalid printf placeholder ({spec_err})")
            entries[name] = (specs, spec_err, translatable)
        if empty_vals:
            violations.append(f"{rel}: empty string value on {len(empty_vals)} key(s) (e.g. {empty_vals[:5]})")
        return entries

    base_entries = _parse(base_path)
    if base_entries is None:
        return violations
    required_base_keys = {key for key, (_, _, translatable) in base_entries.items() if translatable}
    for locale_path in sorted(res_root.glob("values-*/strings.xml")):
        rel = str(locale_path.relative_to(res_root.parent))
        locale_entries = _parse(locale_path)
        if locale_entries is None:
            continue
        missing = sorted(required_base_keys - set(locale_entries))
        extra = sorted(set(locale_entries) - set(base_entries))
        if missing:
            violations.append(f"{rel}: missing {len(missing)} key(s) from values/strings.xml (e.g. {missing[:5]})")
        if extra:
            violations.append(f"{rel}: {len(extra)} extra key(s) absent from values/strings.xml (e.g. {extra[:5]})")
        mismatched = [
            key
            for key in sorted(set(base_entries) & set(locale_entries))
            if base_entries[key][1] is None
            and locale_entries[key][1] is None
            and base_entries[key][0] != locale_entries[key][0]
        ]
        if mismatched:
            violations.append(f"{rel}: printf placeholder mismatch on {len(mismatched)} key(s) (e.g. {mismatched[:5]})")
    return violations


def _find_apple_xcstrings_violations(root: Path) -> list[str]:
    """Validate Apple *.xcstrings JSON integrity, English coverage, non-empty values, and indexed printf placeholder parity."""
    catalogs = [
        p
        for p in sorted(root.rglob("*.xcstrings"))
        if not ({".build", "DerivedData", "node_modules"} & set(p.parts))
    ]
    if not catalogs:
        return ["Missing Apple *.xcstrings localization catalogs"]

    violations: list[str] = []
    for path in catalogs:
        rel = path.relative_to(root).as_posix()
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            violations.append(f"{rel}: invalid JSON ({exc})")
            continue
        if not isinstance(data, dict) or not isinstance(data.get("strings"), dict):
            violations.append(f"{rel}: missing top-level 'strings' object")
            continue
        source_lang = data.get("sourceLanguage")
        if not isinstance(source_lang, str) or not source_lang:
            violations.append(f"{rel}: missing 'sourceLanguage'")
            continue

        missing_en: list[str] = []
        empty_vals: list[str] = []
        placeholder_mismatches: list[str] = []

        for key, entry in data["strings"].items():
            if not isinstance(entry, dict) or entry.get("shouldTranslate") is False:
                continue
            locs = entry.get("localizations")
            if not isinstance(locs, dict) or not locs:
                continue
            if source_lang != "en" and "en" not in locs:
                missing_en.append(key)

            src_loc = locs.get(source_lang)
            src_unit = src_loc.get("stringUnit") if isinstance(src_loc, dict) else None
            ref_text = src_unit["value"] if isinstance(src_unit, dict) and isinstance(src_unit.get("value"), str) else key
            ref_specs, ref_err = _extract_indexed_printf_specs(ref_text, _APPLE_PRINTF_RE)
            if ref_err or ref_specs is None:
                placeholder_mismatches.append(f"{key} [{source_lang}: {ref_err}]")
                continue

            for lang, loc_obj in locs.items():
                if not isinstance(loc_obj, dict):
                    continue
                if "stringUnit" in loc_obj:
                    su = loc_obj["stringUnit"]
                    val = su.get("value") if isinstance(su, dict) else None
                    if not isinstance(val, str) or (key != "" and val == ""):
                        empty_vals.append(f"{key} [{lang}]")
                    else:
                        val_specs, val_err = _extract_indexed_printf_specs(val, _APPLE_PRINTF_RE)
                        if val_err or val_specs != ref_specs:
                            placeholder_mismatches.append(f"{key} [{lang}]")
                variations = loc_obj.get("variations")
                if isinstance(variations, dict):
                    plural = variations.get("plural")
                    if isinstance(plural, dict):
                        for form, form_obj in plural.items():
                            su = form_obj.get("stringUnit") if isinstance(form_obj, dict) else None
                            val = su.get("value") if isinstance(su, dict) else None
                            if not isinstance(val, str) or (key != "" and val == ""):
                                empty_vals.append(f"{key} [{lang}.plural.{form}]")
                                continue
                            form_specs, form_err = _extract_indexed_printf_specs(val, _APPLE_PRINTF_RE)
                            if form_err or form_specs is None:
                                placeholder_mismatches.append(f"{key} [{lang}.plural.{form}]")
                            elif form == "other":
                                if form_specs != ref_specs:
                                    placeholder_mismatches.append(f"{key} [{lang}.plural.{form}]")
                            elif not all(ref_specs.get(idx) == spec for idx, spec in form_specs.items()):
                                placeholder_mismatches.append(f"{key} [{lang}.plural.{form}]")

        if missing_en:
            violations.append(
                f"{rel}: missing 'en' localization on {len(missing_en)} key(s) (e.g. {missing_en[:5]})"
            )
        if empty_vals:
            violations.append(
                f"{rel}: empty stringUnit value on {len(empty_vals)} entry(ies) (e.g. {empty_vals[:5]})"
            )
        if placeholder_mismatches:
            violations.append(
                f"{rel}: printf placeholder mismatch on {len(placeholder_mismatches)} entry(ies) "
                f"(e.g. {placeholder_mismatches[:5]})"
            )
    return violations


def _find_android_webview_violations(android_java_root: Path, markdown_doc_js: str) -> list[str]:
    """Verify Android WebView crash recovery, DOMPurify momoagent:// parity, JS-bridge teardown, and render payload escaping."""
    violations: list[str] = []
    uri_re_match = re.search(r"ALLOWED_URI_REGEXP\s*:\s*/(.+)/([a-z]*)", markdown_doc_js)
    compiled_uri_re: re.Pattern[str] | None = None
    if uri_re_match:
        pattern_src = uri_re_match.group(1).replace(r"\/", "/")
        flags = re.IGNORECASE if "i" in uri_re_match.group(2) else 0
        try:
            compiled_uri_re = re.compile(pattern_src, flags)
        except re.error as exc:
            violations.append(f"markdown-document.js: failed to compile ALLOWED_URI_REGEXP ({exc})")
    else:
        violations.append("markdown-document.js: missing DOMPurify ALLOWED_URI_REGEXP")

    if not android_java_root.is_dir():
        return violations
    kt_files: list[tuple[Path, str, str, str]] = []
    for kt_file in sorted(android_java_root.rglob("*.kt")):
        rel = str(kt_file.relative_to(android_java_root.parent.parent))
        text = kt_file.read_text(encoding="utf-8")
        kt_files.append((kt_file, rel, text, _strip_c_comments(text)))

    def _has_safe_js_quote_escape(src: str) -> bool:
        return (
            "JSON.parse(" in src
            and "JSONObject.quote(" in src
            and (r"\u2028" in src or "\u2028" in src)
            and (r"\u2029" in src or "\u2029" in src)
        )

    safe_js_quote_helpers: set[str] = set()
    for _, _, _, cleaned_src in kt_files:
        for fn_match in re.finditer(r"\bfun\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(", cleaned_src):
            fn_name = fn_match.group(1)
            sig_end = _extract_balanced_parens(cleaned_src, fn_match.end() - 1)
            if not sig_end:
                continue
            after = cleaned_src[sig_end[1] + 1 :]
            brace_or_eq = re.match(r"[^={\n]*([={])", after)
            if not brace_or_eq:
                continue
            if brace_or_eq.group(1) == "{":
                body_ext = _extract_brace_block(after, brace_or_eq.end() - 1)
                fn_body = body_ext[0] if body_ext else ""
            else:
                # Single-expression Kotlin function (`fun foo(...) = ...`) up to next top-level `fun`/`class`/`}`
                expr_start = brace_or_eq.end()
                next_decl = re.search(r"\n\s*(?:private\s+|internal\s+|public\s+)?(?:fun|class|object|interface)\b", after[expr_start:])
                fn_body = after[expr_start : expr_start + next_decl.start()] if next_decl else after[expr_start:]
            if _has_safe_js_quote_escape(fn_body):
                safe_js_quote_helpers.add(fn_name)

    for _, rel, text, cleaned in kt_files:
        if "override fun onRenderProcessGone(" in cleaned and not re.search(r"\bkey\s*\(", cleaned):
            violations.append(
                f"{rel}: implements onRenderProcessGone without Compose key(...) remounting (crashed WebViews stay blank)"
            )
        if compiled_uri_re is not None:
            for host in sorted(set(re.findall(r"\]\(momoagent://([a-z0-9_-]+)/", text))):
                probe = f"momoagent://{host}/probe"
                if not compiled_uri_re.search(probe):
                    violations.append(
                        f"{rel}: emits markdown link '{probe}' that markdown-document.js ALLOWED_URI_REGEXP strips"
                    )
        bridge_names = sorted(set(re.findall(r'\baddJavascriptInterface\s*\([^,\n]+,\s*"([^"]+)"\s*\)', cleaned)))
        if bridge_names and re.search(r"\.\s*destroy\s*\(\s*\)", cleaned):
            for bridge_name in bridge_names:
                if not re.search(rf'\bremoveJavascriptInterface\s*\(\s*"{re.escape(bridge_name)}"\s*\)', cleaned):
                    violations.append(
                        f"{rel}: registers addJavascriptInterface(\"{bridge_name}\") without matching "
                        f"removeJavascriptInterface(\"{bridge_name}\") during WebView teardown"
                    )
            if not re.search(r"\bstopLoading\s*\(\s*\)", cleaned):
                violations.append(
                    f"{rel}: calls addJavascriptInterface(...) and destroy() without stopLoading() during WebView teardown"
                )
        for eval_match in re.finditer(r"\bevaluateJavascript\s*\(", cleaned):
            extracted = _extract_balanced_parens(cleaned, eval_match.end() - 1)
            if not extracted:
                continue
            call_args, _ = extracted
            for render_match in re.finditer(r"\.render\s*\(", call_args):
                render_ext = _extract_balanced_parens(call_args, render_match.end() - 1)
                if not render_ext:
                    continue
                render_arg = render_ext[0]
                if "$" not in render_arg:
                    continue
                inline_safe = "JSON.parse(" in render_arg and _has_safe_js_quote_escape(cleaned)
                helper_calls = re.findall(r"\$\{\s*([A-Za-z_][A-Za-z0-9_]*)\s*\(", render_arg)
                helper_safe = bool(helper_calls) and all(h in safe_js_quote_helpers for h in helper_calls)
                if not (inline_safe or helper_safe):
                    violations.append(
                        f"{rel}: evaluateJavascript(.render(...)) interpolates raw payload without "
                        "JSON.parse(JSONObject.quote(...)) and \\u2028/\\u2029 escaping"
                    )
                    break
    return violations


def _extract_python_function(
    source: str,
    func_name: str,
    *,
    class_name: str | None = None,
) -> str | None:
    """Return exact source text of a Python `def`/`async def` using AST line bounds.

    Prefer this over `re.search(r"def foo\\([\\s\\S]{0,N}?\\ndef bar\\(")` adjacency regexes so
    invariants stay immune to function reordering, helper insertion, or fixed char windows.
    """
    try:
        tree = ast.parse(source)
    except SyntaxError:
        return None
    lines = source.splitlines()
    target: ast.FunctionDef | ast.AsyncFunctionDef | None = None
    if class_name is not None:
        for node in ast.walk(tree):
            if isinstance(node, ast.ClassDef) and node.name == class_name:
                for child in node.body:
                    if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef)) and child.name == func_name:
                        target = child
                        break
                if target is not None:
                    break
    else:
        for child in tree.body:
            if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef)) and child.name == func_name:
                target = child
                break
        if target is None:
            for node in ast.walk(tree):
                if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and node.name == func_name:
                    target = node
                    break
    if target is None or target.end_lineno is None:
        return None
    return "\n".join(lines[target.lineno - 1 : target.end_lineno])


def _strip_swift_comments_and_strings(source: str) -> str:
    """Replace Swift comments and string literals with spaces while preserving line structure."""
    out: list[str] = []
    i = 0
    n = len(source)
    while i < n:
        ch = source[i]
        if ch == "/" and i + 1 < n and source[i + 1] == "/":
            out.append("  ")
            i += 2
            while i < n and source[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if ch == "/" and i + 1 < n and source[i + 1] == "*":
            depth = 1
            out.append("  ")
            i += 2
            while i < n and depth > 0:
                if source[i] == "/" and i + 1 < n and source[i + 1] == "*":
                    depth += 1
                    out.append("  ")
                    i += 2
                elif source[i] == "*" and i + 1 < n and source[i + 1] == "/":
                    depth -= 1
                    out.append("  ")
                    i += 2
                else:
                    out.append("\n" if source[i] == "\n" else " ")
                    i += 1
            continue
        if ch == "#" and i + 1 < n:
            j = i
            while j < n and source[j] == "#":
                j += 1
            if j < n and source[j] == '"':
                hashes = "#" * (j - i)
                is_multi = source.startswith('"""', j)
                delim = ('"""' if is_multi else '"') + hashes
                open_len = (j - i) + (3 if is_multi else 1)
                out.append(" " * open_len)
                i += open_len
                while i < n:
                    if source.startswith(delim, i):
                        out.append(" " * len(delim))
                        i += len(delim)
                        break
                    out.append("\n" if source[i] == "\n" else " ")
                    i += 1
                continue
        if source.startswith('"""', i):
            out.append("   ")
            i += 3
            while i < n:
                if source[i] == "\\" and i + 1 < n:
                    out.append(" " + ("\n" if source[i + 1] == "\n" else " "))
                    i += 2
                    continue
                if source.startswith('"""', i):
                    out.append("   ")
                    i += 3
                    break
                out.append("\n" if source[i] == "\n" else " ")
                i += 1
            continue
        if ch == '"':
            out.append(" ")
            i += 1
            while i < n:
                if source[i] == "\\" and i + 1 < n:
                    out.append("  ")
                    i += 2
                    continue
                if source[i] == '"':
                    out.append(" ")
                    i += 1
                    break
                out.append("\n" if source[i] == "\n" else " ")
                i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def _has_swift_call_site(source: str, symbol: str) -> bool:
    """Return True only when `symbol(` is actually invoked (never satisfied by `func symbol(`)."""
    cleaned = _strip_swift_comments_and_strings(source)
    pattern = re.compile(rf"(?<![\w$]){re.escape(symbol)}(?:\s*<[^>\n]+>)?\s*\(")
    for match in pattern.finditer(cleaned):
        prefix = cleaned[: match.start()]
        if re.search(r"\bfunc\s+$", prefix):
            continue
        return True
    return False


def _extract_swift_functions(source: str) -> list[tuple[str, str, str]]:
    """Extract `(name, signature_params, body)` tuples for top-level/member Swift `func` declarations.

    Balances parentheses across parameter lists (including default closure arguments like `= {}`)
    before extracting the body with `_extract_brace_block`.
    """
    cleaned = _strip_swift_comments_and_strings(source)
    funcs: list[tuple[str, str, str]] = []
    n = len(cleaned)
    for match in re.finditer(r"\bfunc\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^>\n]+>)?\s*\(", cleaned):
        name = match.group(1)
        paren_start = match.end() - 1
        depth = 0
        i = paren_start
        while i < n:
            ch = cleaned[i]
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0:
                    break
            i += 1
        if depth != 0:
            continue
        params = cleaned[paren_start : i + 1]
        brace_idx = cleaned.find("{", i + 1)
        # Skip protocol / abstract declarations that end before any `{` (or start another `func`).
        next_func = cleaned.find("func ", i + 1)
        if brace_idx == -1 or (next_func != -1 and next_func < brace_idx):
            continue
        extracted = _extract_brace_block(cleaned, brace_idx)
        if not extracted:
            continue
        body, _ = extracted
        funcs.append((name, params, body))
    return funcs


def _find_playback_dsp_safety_violations(
    dsp_renderer_swift: str,
    playback_pcm_reader_swift: str,
    desktop_audio_player_swift: str,
) -> list[str]:
    """Verify structural write-target isolation and multi-line temp-file cleanup for playback DSP."""
    violations: list[str] = []
    defer_remove_re = re.compile(r"\bdefer\s*\{[\s\S]*?removeItem\s*\(\s*at:")
    for_writing_re = re.compile(r"AVAudioFile\s*\(\s*forWriting:\s*([^,\n)]+)")

    # 1. EnhancedPlaybackAudioRenderer: AVAudioFile(forWriting:) is ONLY permitted inside renderEnhancedCAF,
    #    and both renderEnhancedWAV(fromData:) and renderEnhancedCAF must clean temp files via defer removeItem.
    cleaned_renderer = _strip_swift_comments_and_strings(dsp_renderer_swift)
    renderer_funcs = _extract_swift_functions(dsp_renderer_swift)
    caf_bodies = [body for name, _, body in renderer_funcs if name == "renderEnhancedCAF"]
    from_data_bodies = [
        body for name, params, body in renderer_funcs
        if name == "renderEnhancedWAV" and "fromData" in params
    ]

    total_renderer_writes = len(for_writing_re.findall(cleaned_renderer))
    caf_writes = sum(len(for_writing_re.findall(body)) for body in caf_bodies)
    if caf_writes == 0:
        violations.append(
            "EnhancedPlaybackAudioRenderer.swift: renderEnhancedCAF must stream to a destination AVAudioFile(forWriting:)"
        )
    if total_renderer_writes != caf_writes:
        violations.append(
            "EnhancedPlaybackAudioRenderer.swift: AVAudioFile(forWriting:) is forbidden outside renderEnhancedCAF"
        )
    if not from_data_bodies or not any(defer_remove_re.search(body) for body in from_data_bodies):
        violations.append(
            "EnhancedPlaybackAudioRenderer.swift: renderEnhancedWAV(fromData:) must clean temporary decode files via defer removeItem(at:)"
        )
    if not caf_bodies or not any(defer_remove_re.search(body) for body in caf_bodies):
        violations.append(
            "EnhancedPlaybackAudioRenderer.swift: renderEnhancedCAF must clean partial output files via defer removeItem(at:)"
        )

    # 2. PlaybackPCMReader: AVAudioFile(forWriting:) is ONLY permitted inside writeClip(to:...)
    #    and must target its explicit destination parameter (never sourceURL / lease audioURL).
    cleaned_reader = _strip_swift_comments_and_strings(playback_pcm_reader_swift)
    reader_funcs = _extract_swift_functions(playback_pcm_reader_swift)
    write_clip_entries = [(params, body) for name, params, body in reader_funcs if name == "writeClip"]
    total_reader_writes = len(for_writing_re.findall(cleaned_reader))
    write_clip_writes = sum(len(for_writing_re.findall(body)) for _, body in write_clip_entries)
    if total_reader_writes != write_clip_writes:
        violations.append(
            "PlaybackPCMReader.swift: AVAudioFile(forWriting:) is forbidden outside writeClip(to:)"
        )
    for params, body in write_clip_entries:
        m_param = re.search(r"\bto\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*URL\b", params)
        allowed_param = m_param.group(1) if m_param else None
        for w_match in for_writing_re.finditer(body):
            target_expr = w_match.group(1).strip()
            if not allowed_param or target_expr != allowed_param:
                violations.append(
                    f"PlaybackPCMReader.swift: writeClip AVAudioFile(forWriting: {target_expr}) must target its output parameter '{allowed_param}'"
                )

    # 3. DesktopAudioPlayer.renderPreparedChunkOffMain: must delete .enhancedTempCAF on cancellation boundary.
    desktop_funcs = _extract_swift_functions(desktop_audio_player_swift)
    off_main_bodies = [body for name, _, body in desktop_funcs if name == "renderPreparedChunkOffMain"]
    if not off_main_bodies or not any(
        "enhancedTempCAF" in body and re.search(r"removeItem\s*\(\s*at:", body)
        for body in off_main_bodies
    ):
        violations.append(
            "DesktopAudioPlayer.swift: renderPreparedChunkOffMain must remove .enhancedTempCAF files on cancellation/error exits"
        )

    return violations


def _find_swift_private_stored_memberwise_init_violations(source: str, rel_path: str) -> list[str]:
    """Flag Swift structs whose plain `private var/let` stored properties make the synthesized
    memberwise `init` inaccessible to callers outside the struct under Swift 6.2 (Xcode 26.6).

    Xcode 27.0+ (Swift 6.3) relaxes memberwise init synthesis when private stored properties have
    default values, masking errors that break CI Release archives on Xcode 26.6.
    """
    stripped = _strip_swift_comments_and_strings(source)
    violations: list[str] = []
    struct_re = re.compile(
        r"\b(?:(?:public|internal|fileprivate|private|open|nonisolated|indirect)\s+)*struct\s+([A-Za-z_]\w*)\b"
    )
    prop_wrapper_re = re.compile(r"@\w+(?:\([^)]*\))?\s*$")

    for match in struct_re.finditer(stripped):
        name = match.group(1)
        brace_open = stripped.find("{", match.end())
        if brace_open == -1:
            continue
        # Ensure we didn't jump past a semicolon/newline into an unrelated block.
        header = stripped[match.end():brace_open]
        if ";" in header:
            continue
        depth = 0
        brace_close = -1
        for idx in range(brace_open, len(stripped)):
            ch = stripped[idx]
            if ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    brace_close = idx
                    break
        if brace_close == -1:
            continue

        body = stripped[brace_open + 1:brace_close]
        # Walk direct members at brace depth 0 inside the struct body.
        has_explicit_init = False
        private_stored_props: list[str] = []
        member_depth = 0
        paren_depth = 0
        stmt_chars: list[str] = []
        # Collect direct-level statements delimited by newlines or semicolons at depth 0.
        direct_lines: list[str] = []
        for ch in body:
            if ch == "(":
                paren_depth += 1
                if member_depth == 0:
                    stmt_chars.append(ch)
            elif ch == ")":
                paren_depth = max(0, paren_depth - 1)
                if member_depth == 0:
                    stmt_chars.append(ch)
            elif ch == "{":
                if member_depth == 0:
                    stmt_chars.append("{")
                member_depth += 1
            elif ch == "}":
                member_depth = max(0, member_depth - 1)
                if member_depth == 0:
                    stmt_chars.append("}")
                    direct_lines.append("".join(stmt_chars))
                    stmt_chars = []
            elif ch in ("\n", ";") and member_depth == 0 and paren_depth == 0:
                if stmt_chars:
                    direct_lines.append("".join(stmt_chars))
                    stmt_chars = []
            else:
                if member_depth == 0:
                    stmt_chars.append(ch)
        if stmt_chars:
            direct_lines.append("".join(stmt_chars))

        prev_attr_only = False
        for raw_stmt in direct_lines:
            stmt = raw_stmt.strip()
            if not stmt:
                continue
            if re.match(r"^(?:@\w+(?:\([^)]*\))?\s*)+$", stmt):
                prev_attr_only = True
                continue
            if re.match(
                r"^(?:(?:@\w+(?:\([^)]*\))?|public|internal|fileprivate|private|open|nonisolated|convenience|required|override)\s+)*init\s*[?!]?\s*(?:<[^>]+>)?\s*\(",
                stmt,
            ):
                has_explicit_init = True
                prev_attr_only = False
                continue
            # Check for plain (non-static, non-property-wrapped) `private var/let` stored property.
            m_priv = re.match(
                r"^(?P<prefix>(?:@\w+(?:\([^)]*\))?\s+)*)"
                r"(?:(?:nonisolated|lazy|weak|unowned)\s+)*"
                r"private\s+(?:(?:lazy|weak|unowned)\s+)*"
                r"(var|let)\s+([A-Za-z_]\w*)\b(?P<rest>.*)$",
                stmt,
            )
            if m_priv:
                prefix = m_priv.group("prefix").strip()
                decl_kind = m_priv.group(2)  # "var" or "let"
                prop_name = m_priv.group(3)
                rest = m_priv.group("rest").strip()
                is_wrapped = prev_attr_only or bool(prefix and prop_wrapper_re.search(prefix))
                # Computed property: has `{` without an `=` initializer before `{`.
                eq_pos = rest.find("=")
                brace_pos = rest.find("{")
                is_computed = brace_pos != -1 and (eq_pos == -1 or brace_pos < eq_pos)
                # Initialized `private let x = ...` is omitted from Swift's synthesized memberwise init.
                is_initialized_let = decl_kind == "let" and eq_pos != -1 and not is_computed
                if not is_wrapped and not is_computed and not is_initialized_let:
                    private_stored_props.append(prop_name)
            prev_attr_only = False

        if has_explicit_init or not private_stored_props:
            continue

        # Check if constructed via non-empty `StructName(arg...)` outside the struct's own body.
        # Empty `StructName()` invokes Swift's default `init()` (when all properties have defaults),
        # whereas passing any argument invokes the synthesized memberwise `init`, which is `private` in Swift 6.2.
        outside = stripped[:match.start()] + "\n" + stripped[brace_close + 1:]
        if re.search(rf"(?<!\.)\b{re.escape(name)}\s*\(\s*[^)\s]", outside):
            props = ", ".join(private_stored_props)
            violations.append(
                f"{rel_path}: struct `{name}` has plain private stored propert(ies) ({props}) "
                f"without an explicit `init(...)` but is constructed outside its body — Swift 6.2 "
                f"(Xcode 26.6) synthesizes a `private` memberwise init and fails Release archive"
            )

    return violations


def _find_unguarded_macos_lazy_text_selection_violations(source: str, rel_path: str) -> list[str]:
    """Flag `.textSelection(.enabled)` reachable on macOS inside any SwiftUI Lazy*Stack/Lazy*Grid.

    On macOS 26, AppKit SelectionOverlay inside a SwiftUI Lazy container can trigger an infinite
    `invalidateIntrinsicContentSize -> GraphHost.flushTransactions()` RunLoop livelock and
    unbounded `@autoreleasepool` growth. Guard every such modifier with `#if !os(macOS)` /
    `#if os(iOS)` (or `#if os(macOS) ... #else ... #endif`).
    """
    stripped = _strip_swift_comments_and_strings(source)
    violations: list[str] = []
    # Stack entries: (is_macos_branch_active, invert_on_else)
    if_stack: list[tuple[bool, bool]] = []
    brace_depth = 0
    lazy_depths: list[int] = []
    pending_lazy = False
    lazy_re = re.compile(r"\bLazy(?:V|H)(?:Stack|Grid)\b")

    for lineno, line in enumerate(stripped.splitlines(), 1):
        s = line.strip()
        if s.startswith("#if "):
            cond = s[4:].strip()
            if re.search(r"!\s*os\s*\(\s*macOS\s*\)", cond) or re.search(
                r"\bos\s*\(\s*(?:iOS|watchOS|tvOS|visionOS)\s*\)", cond
            ):
                if_stack.append((False, True))
            elif re.search(r"\bos\s*\(\s*macOS\s*\)", cond):
                if_stack.append((True, True))
            else:
                if_stack.append((True, False))
            continue
        if s.startswith("#elseif "):
            cond = s[8:].strip()
            if if_stack:
                if_stack.pop()
            if re.search(r"!\s*os\s*\(\s*macOS\s*\)", cond) or re.search(
                r"\bos\s*\(\s*(?:iOS|watchOS|tvOS|visionOS)\s*\)", cond
            ):
                if_stack.append((False, True))
            elif re.search(r"\bos\s*\(\s*macOS\s*\)", cond):
                if_stack.append((True, True))
            else:
                if_stack.append((True, False))
            continue
        if s.startswith("#else"):
            if if_stack:
                active, invert = if_stack.pop()
                if_stack.append((not active if invert else active, False))
            continue
        if s.startswith("#endif"):
            if if_stack:
                if_stack.pop()
            continue

        macos_active = all(active for active, _ in if_stack)
        if macos_active and lazy_re.search(line):
            pending_lazy = True

        # Update brace depth character-by-character so same-line `{ ... }` stays exact.
        for ch in line:
            if ch == "{":
                brace_depth += 1
                if pending_lazy:
                    lazy_depths.append(brace_depth)
                    pending_lazy = False
            elif ch == "}":
                brace_depth = max(0, brace_depth - 1)
                while lazy_depths and brace_depth < lazy_depths[-1]:
                    lazy_depths.pop()

        if macos_active and lazy_depths and ".textSelection(.enabled)" in line:
            violations.append(
                f"{rel_path}:{lineno}: unguarded `.textSelection(.enabled)` inside macOS Lazy container "
                f"(guard inside `#if !os(macOS)` to prevent macOS 26 SelectionOverlay livelock and memory leak)"
            )

    return violations


def _iter_workflow_run_blocks(yaml_text: str) -> list[tuple[int, str, list[str]]]:
    """Extract `(start_lineno, shell, block_lines)` for every GitHub Actions `run:` block without external YAML deps."""
    blocks: list[tuple[int, str, list[str]]] = []
    lines = yaml_text.splitlines()
    step_shell_by_indent: dict[int, str] = {}
    idx = 0
    while idx < len(lines):
        line = lines[idx]
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            idx += 1
            continue
        indent = len(line) - len(line.lstrip(" "))
        # Reset tracked step shell when leaving a mapping/step indentation level or starting a new list item.
        if stripped.startswith("- "):
            step_shell_by_indent = {k: v for k, v in step_shell_by_indent.items() if k < indent}
            prop_indent = indent + 2
        else:
            step_shell_by_indent = {k: v for k, v in step_shell_by_indent.items() if k <= indent}
            prop_indent = indent

        m_shell = re.match(r"^\s*(?:-\s+)?shell:\s*['\"]?([^'\"#\n]+?)['\"]?\s*(?:#.*)?$", line)
        if m_shell:
            step_shell_by_indent[prop_indent] = m_shell.group(1).strip()
            idx += 1
            continue

        m_run = re.match(r"^(\s*)(?:-\s+)?run:\s*(\|[+-]?|>[+-]?)?\s*(.*)$", line)
        if not m_run:
            idx += 1
            continue
        base_indent = len(m_run.group(1))
        block_indicator = m_run.group(2)
        inline_cmd = m_run.group(3).strip()
        start_lineno = idx + 1
        block_lines: list[str] = []
        if block_indicator:
            idx += 1
            content_indent: int | None = None
            while idx < len(lines):
                cur = lines[idx]
                if not cur.strip():
                    block_lines.append("")
                    idx += 1
                    continue
                cur_indent = len(cur) - len(cur.lstrip(" "))
                if content_indent is None:
                    if cur_indent <= base_indent:
                        break
                    content_indent = cur_indent
                if cur_indent < content_indent:
                    break
                block_lines.append(cur[content_indent:])
                idx += 1
        else:
            if inline_cmd:
                block_lines.append(inline_cmd)
            idx += 1

        shell = step_shell_by_indent.get(prop_indent, "")
        # Also peek ahead within the same step mapping in case `shell:` appears after `run:`.
        if not shell:
            peek = idx
            while peek < len(lines):
                pl = lines[peek]
                ps = pl.strip()
                if not ps or ps.startswith("#"):
                    peek += 1
                    continue
                pindent = len(pl) - len(pl.lstrip(" "))
                if pindent < prop_indent or (pindent <= base_indent and ps.startswith("- ")):
                    break
                if pindent == prop_indent:
                    m_after_shell = re.match(r"^\s*shell:\s*['\"]?([^'\"#\n]+?)['\"]?\s*(?:#.*)?$", pl)
                    if m_after_shell:
                        shell = m_after_shell.group(1).strip()
                        break
                peek += 1

        blocks.append((start_lineno, shell, block_lines))
    return blocks


def _find_unprotected_workflow_xcodebuild_pipes(yaml_text: str, rel_path: str) -> list[str]:
    """Flag GitHub Actions `run:` blocks that pipe `xcodebuild` without enabling `pipefail`."""
    violations: list[str] = []
    for start_lineno, _shell, block_lines in _iter_workflow_run_blocks(yaml_text):
        # Rejoin backslash-continued logical commands inside this run block.
        logical_cmds: list[str] = []
        buf = ""
        for bl in block_lines:
            stripped_bl = bl.strip()
            if not stripped_bl or stripped_bl.startswith("#"):
                if buf:
                    logical_cmds.append(buf)
                    buf = ""
                continue
            if stripped_bl.endswith("\\"):
                buf += " " + stripped_bl[:-1].strip()
            else:
                buf = (buf + " " + stripped_bl).strip() if buf else stripped_bl
                logical_cmds.append(buf)
                buf = ""
        if buf:
            logical_cmds.append(buf)

        pipefail_enabled = False
        for cmd in logical_cmds:
            if re.search(r"\bset\s+[^\n]*-o\s+pipefail\b", cmd) or re.search(r"\bset\s+-[A-Za-z]*o\s+pipefail\b", cmd):
                pipefail_enabled = True
            # Match a real pipe `|` (not logical OR `||`) after `xcodebuild`.
            if re.search(r"\bxcodebuild\b", cmd) and re.search(r"(?<!\|)\|(?!\|)", cmd):
                if not pipefail_enabled:
                    violations.append(
                        f"{rel_path}:{start_lineno}: `run:` block pipes `xcodebuild` without `set -o pipefail` "
                        f"(masks compile failures as exit 0; enable `set -euo pipefail` or capture log file)"
                    )
                    break

    return violations


_CLIENT_PAYLOAD_OBJ_RE = re.compile(
    r"""(?:\\?"client_payload\\?"|'client_payload'|\bclient_payload)\s*:\s*\{"""
)
_GHA_EXPR_RE = re.compile(r"\$\{\{[\s\S]*?\}\}")


def _count_object_literal_top_level_entries(text: str, open_brace_idx: int) -> tuple[int, int] | None:
    """Count top-level comma-separated entries inside `{ ... }` starting at `open_brace_idx`.

    Handles nested `{}`/`[]`, single/double-quoted strings (including backslash-escaped quotes),
    and `#` comments so jq/JSON `client_payload` objects count accurately across single/multi-line layouts.
    """
    if open_brace_idx < 0 or open_brace_idx >= len(text) or text[open_brace_idx] != "{":
        return None
    depth = 0
    bracket_depth = 0
    entries = 0
    has_token = False
    i = open_brace_idx
    n = len(text)
    while i < n:
        ch = text[i]
        # Inside shell double-quoted strings, jq/JSON often writes `\"key\"`; normalize by skipping escaped quotes cleanly.
        if ch == "\\" and i + 1 < n and text[i + 1] == '"':
            if depth == 1 and bracket_depth == 0:
                has_token = True
            i += 2
            while i < n:
                if text[i] == "\\" and i + 1 < n and text[i + 1] == '"':
                    i += 2
                    break
                if text[i] == "\\" and i + 1 < n:
                    i += 2
                    continue
                i += 1
            continue
        if ch in ('"', "'"):
            quote = ch
            if depth == 1 and bracket_depth == 0:
                has_token = True
            i += 1
            while i < n:
                if text[i] == "\\" and quote == '"' and i + 1 < n:
                    i += 2
                    continue
                if text[i] == quote:
                    i += 1
                    break
                i += 1
            continue
        if ch == "#":
            nl = text.find("\n", i + 1)
            i = n if nl == -1 else nl + 1
            continue
        if ch == "{":
            if depth == 1 and bracket_depth == 0:
                has_token = True
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                if has_token:
                    entries += 1
                return entries, i
        elif ch == "[":
            if depth == 1 and bracket_depth == 0:
                has_token = True
            bracket_depth += 1
        elif ch == "]":
            if bracket_depth > 0:
                bracket_depth -= 1
        elif ch == "," and depth == 1 and bracket_depth == 0:
            if has_token:
                entries += 1
                has_token = False
        elif not ch.isspace() and depth == 1 and bracket_depth == 0:
            has_token = True
        i += 1
    return None


def _find_workflow_dispatch_payload_violations(
    yaml_text: str,
    rel_path: str,
    *,
    max_keys: int = 10,
) -> list[str]:
    """Flag GitHub `repository_dispatch` `client_payload` objects exceeding GitHub REST API's 10-property ceiling."""
    violations: list[str] = []
    for match in _CLIENT_PAYLOAD_OBJ_RE.finditer(yaml_text):
        open_brace = match.end() - 1
        counted = _count_object_literal_top_level_entries(yaml_text, open_brace)
        if counted is None:
            continue
        key_count, _close_idx = counted
        if key_count > max_keys:
            lineno = yaml_text.count("\n", 0, match.start()) + 1
            violations.append(
                f"{rel_path}:{lineno}: repository_dispatch `client_payload` has {key_count} top-level properties "
                f"(GitHub REST API rejects >{max_keys} with HTTP 422; nest related fields into sub-objects)"
            )
    return violations


def _is_posix_bash_shell(shell: str) -> bool:
    norm = (shell or "").strip().lower()
    if not norm:
        return True
    first_token = norm.split()[0]
    return first_token in {"bash", "sh"}


def _import_yaml_safe_loader():
    """Return a `safe_load(text)` callable using PyYAML or ruamel.yaml, or None if neither is installed."""
    try:
        import yaml  # type: ignore[import-not-found]

        return yaml.safe_load
    except Exception:
        pass
    try:
        from ruamel.yaml import YAML  # type: ignore[import-not-found]

        parser = YAML(typ="safe")
        return parser.load
    except Exception:
        return None


def _find_workflow_yaml_and_shell_violations(
    yaml_text: str,
    rel_path: str,
    *,
    require_yaml: bool = False,
    use_yaml_parser: bool = True,
) -> list[str]:
    """Validate GitHub Actions workflow YAML parseability (via PyYAML/ruamel.yaml) and `bash -n` syntax on shell `run:` steps."""
    violations: list[str] = []
    run_steps: list[tuple[str, str, str]] = []

    yaml_load = _import_yaml_safe_loader() if use_yaml_parser else None

    if yaml_load is not None:
        try:
            parsed = yaml_load(yaml_text)
        except Exception as exc:
            return [f"{rel_path}: invalid YAML syntax: {exc}"]
        if not isinstance(parsed, dict) or not isinstance(parsed.get("jobs"), dict):
            return [f"{rel_path}: workflow YAML must decode to a mapping containing `jobs`"]
        default_shell = ""
        defaults = parsed.get("defaults")
        if isinstance(defaults, dict) and isinstance(defaults.get("run"), dict):
            default_shell = str(defaults["run"].get("shell") or "")
        for job_id, job in parsed["jobs"].items():
            if not isinstance(job, dict):
                continue
            job_shell = default_shell
            job_defaults = job.get("defaults")
            if isinstance(job_defaults, dict) and isinstance(job_defaults.get("run"), dict):
                job_shell = str(job_defaults["run"].get("shell") or job_shell)
            steps = job.get("steps")
            if not isinstance(steps, list):
                continue
            for step_idx, step in enumerate(steps, start=1):
                if not isinstance(step, dict) or "run" not in step or not isinstance(step["run"], str):
                    continue
                step_shell = str(step.get("shell") or job_shell)
                step_name = str(step.get("name") or f"step #{step_idx}")
                run_steps.append((f"job `{job_id}` / {step_name}", step_shell, step["run"]))
    else:
        if require_yaml:
            return [f"{rel_path}: PyYAML or ruamel.yaml is required for workflow YAML validation"]
        for start_lineno, step_shell, block_lines in _iter_workflow_run_blocks(yaml_text):
            run_steps.append((f"line {start_lineno}", step_shell, "\n".join(block_lines)))

    bash_bin = shutil.which("bash")
    if bash_bin is None:
        return violations

    for label, step_shell, script in run_steps:
        if not _is_posix_bash_shell(step_shell):
            continue
        sanitized = _GHA_EXPR_RE.sub("__GHA_EXPR__", script)
        proc = subprocess.run(
            [bash_bin, "-n"],
            input=sanitized,
            text=True,
            capture_output=True,
            check=False,
        )
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout or "syntax error").strip().splitlines()[0]
            violations.append(f"{rel_path} ({label}): shell syntax error (`bash -n`): {err}")

    return violations


_SCHEMA_HELPER_NAME_RE = re.compile(r"^(?:ensure|init)_[a-z0-9_]*_schema$")
_ANY_SCHEMA_HELPER_NAME_RE = re.compile(r"^_?(?:ensure|init)(?:_[a-z0-9_]+)?_schema(?:_[a-z0-9_]+)?$")
_SQLITE_PER_CONN_PRAGMA_RE = re.compile(
    r"(?i)\bPRAGMA\s+(?:[a-z_]+\.)?(synchronous|busy_timeout|foreign_keys|temp_store|cache_size|query_only)\s*(?:=|\()"
)
_SCHEMA_READY_IDENT_RE = re.compile(r"schema_ready", re.IGNORECASE)
_SCHEMA_CACHE_GUARD_RE = re.compile(r"(?:schema_ready|initialized_[a-z0-9_]*db|needs_init)", re.IGNORECASE)
_SET_MUTATING_METHODS = frozenset({"add", "update", "discard", "remove", "pop", "clear"})
_FENCE_TOKEN_IN_REGEX_RE = re.compile(r"(?:```|`\{3|~\{3|\[`~\]|\[~`\])")
_MULTILINE_BODY_IN_REGEX_RE = re.compile(r"(?:\\s\\S|\[\\s\\S\]|\.\*\?|\.\+\?|\[\^`\]|\\1)")


def _parse_macapp_python_asts(macapp_root: Path) -> tuple[list[tuple[Path, ast.Module]], list[str]]:
    parsed: list[tuple[Path, ast.Module]] = []
    errors: list[str] = []
    for sub in ("Context", "Runtime", "Access"):
        sub_dir = macapp_root / sub
        if not sub_dir.is_dir():
            continue
        for path in sorted(sub_dir.rglob("*.py")):
            if "__pycache__" in path.parts or path.name.startswith("test_"):
                continue
            rel = str(path.relative_to(macapp_root))
            try:
                tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
            except SyntaxError as exc:
                errors.append(f"{rel}: syntax error ({exc})")
                continue
            parsed.append((path, tree))
    return parsed, errors


def _is_type_checking_guard(test: ast.AST) -> bool:
    return (isinstance(test, ast.Name) and test.id == "TYPE_CHECKING") or (
        isinstance(test, ast.Attribute) and test.attr == "TYPE_CHECKING"
    )


def _iter_child_stmt_blocks(stmt: ast.stmt, *, skip_type_checking: bool = False):
    if isinstance(stmt, ast.If):
        if not (skip_type_checking and _is_type_checking_guard(stmt.test)):
            yield stmt.body
        if stmt.orelse:
            yield stmt.orelse
    elif isinstance(stmt, (ast.With, ast.AsyncWith)):
        yield stmt.body
    elif isinstance(stmt, (ast.For, ast.AsyncFor, ast.While)):
        yield stmt.body
        if stmt.orelse:
            yield stmt.orelse
    elif isinstance(stmt, ast.Try):
        yield stmt.body
        for handler in stmt.handlers:
            yield handler.body
        if stmt.orelse:
            yield stmt.orelse
        if stmt.finalbody:
            yield stmt.finalbody


def _iter_name_assignments(stmt: ast.stmt):
    if isinstance(stmt, ast.Assign):
        for target in stmt.targets:
            if isinstance(target, ast.Name):
                yield target.id, stmt.value
    elif isinstance(stmt, ast.AnnAssign) and isinstance(stmt.target, ast.Name) and stmt.value is not None:
        yield stmt.target.id, stmt.value


def _ast_matches_ident(node: ast.AST, pattern: re.Pattern[str]) -> bool:
    for sub in ast.walk(node):
        if isinstance(sub, ast.Name) and pattern.search(sub.id):
            return True
        if isinstance(sub, ast.Attribute) and pattern.search(sub.attr):
            return True
    return False


def _ast_has_schema_ready_cache(node: ast.AST) -> bool:
    return _ast_matches_ident(node, _SCHEMA_READY_IDENT_RE)


def _walk_without_nested_defs(node: ast.AST):
    yield node
    for child in ast.iter_child_nodes(node):
        if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            continue
        yield from _walk_without_nested_defs(child)


def _ast_stmts_always_return(stmts: list[ast.stmt]) -> bool:
    for stmt in stmts:
        if isinstance(stmt, ast.Return):
            return True
        if isinstance(stmt, (ast.With, ast.AsyncWith)) and _ast_stmts_always_return(stmt.body):
            return True
        if (
            isinstance(stmt, ast.If)
            and stmt.orelse
            and _ast_stmts_always_return(stmt.body)
            and _ast_stmts_always_return(stmt.orelse)
        ):
            return True
    return False


def _sql_literal_text(expr: ast.AST) -> str | None:
    if isinstance(expr, ast.Constant) and isinstance(expr.value, str):
        return expr.value
    if isinstance(expr, ast.JoinedStr):
        return "".join(
            part.value if isinstance(part, ast.Constant) and isinstance(part.value, str) else "{}"
            for part in expr.values
        )
    return None


def _find_per_conn_pragmas_in_node(node: ast.AST) -> list[tuple[int, str]]:
    found: list[tuple[int, str]] = []
    for sub in _walk_without_nested_defs(node):
        if not isinstance(sub, ast.Call):
            continue
        _, name = _ast_call_name(sub)
        if name not in ("execute", "executescript") or not sub.args:
            continue
        sql_text = _sql_literal_text(sub.args[0])
        if sql_text:
            for match in _SQLITE_PER_CONN_PRAGMA_RE.finditer(sql_text):
                found.append((sub.lineno, match.group(1).lower()))
    return found


def _find_sqlite_cached_per_connection_pragma_violations(macapp_root: Path) -> list[str]:
    """Flag per-connection SQLite PRAGMAs trapped inside schema-ready caches or schema-init helpers.

    Unlike `PRAGMA journal_mode=WAL` (persisted in the database header), `synchronous`,
    `busy_timeout`, `foreign_keys`, `temp_store`, `cache_size`, and `query_only` apply per
    connection and silently revert to defaults on cached 2nd+ connections when placed inside
    `*_SCHEMA_READY*` guards or schema-init helpers.
    """
    parsed, violations = _parse_macapp_python_asts(macapp_root)
    for path, tree in parsed:
        rel = str(path.relative_to(macapp_root))
        reported: set[tuple[int, str]] = set()

        def _record(lineno: int, pragma: str, context: str) -> None:
            key = (lineno, pragma)
            if key in reported:
                return
            reported.add(key)
            violations.append(
                f"{rel}:{lineno}: per-connection `PRAGMA {pragma}` runs inside {context}; "
                "execute connection-scoped PRAGMAs on every connection outside schema-ready cache guards "
                "(CODING_STANDARDS.md §2)"
            )

        def _scan_stmts(stmts: list[ast.stmt], *, in_schema_guard: bool, fn_name: str) -> bool:
            after_cache_return = in_schema_guard
            for stmt in stmts:
                if isinstance(stmt, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                    continue
                if after_cache_return:
                    for lineno, pragma in _find_per_conn_pragmas_in_node(stmt):
                        _record(lineno, pragma, f"schema-cached path in {fn_name}()")
                    continue
                if isinstance(stmt, ast.If) and _ast_matches_ident(stmt.test, _SCHEMA_CACHE_GUARD_RE):
                    _scan_stmts(stmt.body, in_schema_guard=True, fn_name=fn_name)
                    _scan_stmts(stmt.orelse, in_schema_guard=True, fn_name=fn_name)
                    if _ast_stmts_always_return(stmt.body) or _ast_stmts_always_return(stmt.orelse):
                        after_cache_return = True
                    continue
                if isinstance(stmt, (ast.With, ast.AsyncWith)):
                    if _scan_stmts(stmt.body, in_schema_guard=False, fn_name=fn_name):
                        after_cache_return = True
                elif isinstance(stmt, ast.Try):
                    body_cached = _scan_stmts(stmt.body, in_schema_guard=False, fn_name=fn_name)
                    for handler in stmt.handlers:
                        _scan_stmts(handler.body, in_schema_guard=False, fn_name=fn_name)
                    _scan_stmts(stmt.orelse, in_schema_guard=body_cached, fn_name=fn_name)
                    _scan_stmts(stmt.finalbody, in_schema_guard=False, fn_name=fn_name)
                    if body_cached:
                        after_cache_return = True
                else:
                    for block in _iter_child_stmt_blocks(stmt):
                        _scan_stmts(block, in_schema_guard=False, fn_name=fn_name)
            return after_cache_return

        for node in ast.walk(tree):
            if not isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
                continue
            if _ANY_SCHEMA_HELPER_NAME_RE.match(node.name):
                for lineno, pragma in _find_per_conn_pragmas_in_node(node):
                    _record(lineno, pragma, f"schema-init helper {node.name}()")
            else:
                _scan_stmts(node.body, in_schema_guard=False, fn_name=node.name)
    return violations


def _find_python_module_all_export_violations(macapp_root: Path) -> list[str]:
    """Verify Python `__all__` integrity and relative re-export <-> submodule `__all__` symmetry."""
    parsed, violations = _parse_macapp_python_asts(macapp_root)
    mod_all_sets: dict[Path, set[str]] = {}
    mod_records: list[tuple[Path, ast.Module, str, set[str], list[str], bool, list[tuple[int, str | None]]]] = []

    def _resolve_relative_import(path: Path, level: int, module: str | None) -> Path | None:
        if level < 1 or level > len(path.parents):
            return None
        base = path.parents[level - 1]
        parts = module.split(".") if module else []
        candidates = (
            [base.joinpath(*parts).with_suffix(".py"), base.joinpath(*parts, "__init__.py")]
            if parts
            else [base / "__init__.py"]
        )
        return next((cand for cand in candidates if cand in mod_all_sets), None)

    def _extract_getattr_guarded_names(fn: ast.FunctionDef) -> set[str]:
        if not fn.args.args:
            return set()
        param = fn.args.args[0].arg
        names: set[str] = set()
        for sub in ast.walk(fn):
            if not isinstance(sub, ast.Compare) or not (isinstance(sub.left, ast.Name) and sub.left.id == param):
                continue
            for op, comp in zip(sub.ops, sub.comparators):
                if isinstance(op, ast.Eq) and isinstance(comp, ast.Constant) and isinstance(comp.value, str):
                    names.add(comp.value)
                elif isinstance(op, ast.In) and isinstance(comp, (ast.Tuple, ast.List, ast.Set)):
                    for elt in comp.elts:
                        if isinstance(elt, ast.Constant) and isinstance(elt.value, str):
                            names.add(elt.value)
        return names

    def _extract_all_literal(expr: ast.AST | None) -> tuple[list[str] | None, bool]:
        if isinstance(expr, ast.Call):
            owner, cname = _ast_call_name(expr)
            if owner is None and cname in ("list", "tuple", "set", "frozenset") and not expr.keywords:
                if not expr.args:
                    return [], False
                if len(expr.args) == 1:
                    expr = expr.args[0]
        if not isinstance(expr, (ast.List, ast.Tuple, ast.Set)):
            return None, False
        items: list[str] = []
        for elt in expr.elts:
            if not (isinstance(elt, ast.Constant) and isinstance(elt.value, str)):
                return None, True
            items.append(elt.value)
        return items, False

    def _collect_runtime_defs_and_imports(
        stmts: list[ast.stmt],
        defs: set[str],
        rel_imports: list[ast.ImportFrom],
        star_imports: list[tuple[int, str | None]],
    ) -> bool:
        has_external_star = False
        for stmt in stmts:
            if isinstance(stmt, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                defs.add(stmt.name)
            elif isinstance(stmt, ast.Assign):
                for tgt in stmt.targets:
                    defs.update(_extract_assigned_names(tgt))
            elif isinstance(stmt, ast.AnnAssign):
                defs.update(_extract_assigned_names(stmt.target))
            elif isinstance(stmt, ast.Import):
                for alias in stmt.names:
                    defs.add(alias.asname or alias.name.split(".")[0])
            elif isinstance(stmt, ast.ImportFrom):
                if stmt.level >= 1:
                    rel_imports.append(stmt)
                for alias in stmt.names:
                    if alias.name == "*":
                        if stmt.level >= 1:
                            star_imports.append((stmt.level, stmt.module))
                        else:
                            has_external_star = True
                    else:
                        defs.add(alias.asname or alias.name)
            else:
                for block in _iter_child_stmt_blocks(stmt, skip_type_checking=True):
                    if _collect_runtime_defs_and_imports(block, defs, rel_imports, star_imports):
                        has_external_star = True
        return has_external_star

    rel_imports_by_path: dict[Path, list[ast.ImportFrom]] = {}
    for path, tree in parsed:
        rel = str(path.relative_to(macapp_root))
        defs: set[str] = set()
        rel_imports: list[ast.ImportFrom] = []
        star_imports: list[tuple[int, str | None]] = []
        has_external_star = _collect_runtime_defs_and_imports(tree.body, defs, rel_imports, star_imports)
        rel_imports_by_path[path] = rel_imports

        getattr_fn = next(
            (stmt for stmt in tree.body if isinstance(stmt, ast.FunctionDef) and stmt.name == "__getattr__"),
            None,
        )
        skip_undef_check = has_external_star
        if getattr_fn is not None:
            lazy_names = _extract_getattr_guarded_names(getattr_fn)
            if lazy_names:
                defs.update(lazy_names)
            else:
                skip_undef_check = True

        all_items: list[str] | None = None
        for stmt in tree.body:
            for name, val in _iter_name_assignments(stmt):
                if name != "__all__":
                    continue
                extracted, bad_elt = _extract_all_literal(val)
                if bad_elt:
                    violations.append(f"{rel}: __all__ contains non-string literal entry")
                all_items = extracted
            if (
                isinstance(stmt, ast.AugAssign)
                and isinstance(stmt.target, ast.Name)
                and stmt.target.id == "__all__"
            ):
                if isinstance(stmt.op, ast.Add) and all_items is not None:
                    extra, bad_elt = _extract_all_literal(stmt.value)
                    if bad_elt:
                        violations.append(f"{rel}: __all__ += contains non-string literal entry")
                        all_items = None
                    elif extra is None:
                        all_items = None
                    else:
                        all_items.extend(extra)
                else:
                    all_items = None

        if all_items is None:
            continue
        dups = sorted(name for name, count in Counter(all_items).items() if count > 1)
        if dups:
            violations.append(f"{rel}: duplicate entries in __all__: {dups}")
        mod_all_sets[path] = set(all_items)
        mod_records.append((path, tree, rel, defs, all_items, skip_undef_check, star_imports))

    for path, _tree, rel, defs, all_items, skip_undef_check, star_imports in mod_records:
        all_set = mod_all_sets[path]
        effective_defs = set(defs)
        unresolved_star = skip_undef_check
        for level, module in star_imports:
            target = _resolve_relative_import(path, level, module)
            if target is not None:
                effective_defs.update(mod_all_sets[target])
            else:
                unresolved_star = True
        if not unresolved_star:
            missing = sorted(name for name in all_set if name not in effective_defs)
            if missing:
                violations.append(f"{rel}: __all__ exports undefined symbol(s): {missing}")

        for stmt in rel_imports_by_path[path]:
            target_path = _resolve_relative_import(path, stmt.level, stmt.module)
            if target_path is None:
                continue
            sub_all = mod_all_sets[target_path]
            sub_rel = str(target_path.relative_to(macapp_root))
            for alias in stmt.names:
                if alias.name == "*":
                    continue
                exported_as = alias.asname or alias.name
                if exported_as in all_set and alias.name not in sub_all:
                    violations.append(
                        f"{rel}: re-exports `{alias.name}` in __all__ from `{sub_rel}`, "
                        f"but `{alias.name}` is missing from `{sub_rel}:__all__`"
                    )
    return violations


def _find_superagent_upstream_manifest_violations(
    manifest_text: str, rel_path: str = "Vendor/SuperAgent.UPSTREAM.json"
) -> list[str]:
    """Validate `Vendor/SuperAgent.UPSTREAM.json` structure and non-empty string `local_patches` entries."""
    try:
        data = json.loads(manifest_text)
    except json.JSONDecodeError as exc:
        return [f"{rel_path}: invalid JSON: {exc}"]
    patches = data.get("local_patches") if isinstance(data, dict) else None
    if not isinstance(patches, list) or not patches:
        return [f"{rel_path}: must be a JSON object with a non-empty `local_patches` list"]
    violations: list[str] = []
    for idx, entry in enumerate(patches):
        if not isinstance(entry, dict):
            violations.append(f"{rel_path}: local_patches[{idx}] must be an object")
            continue
        for field in ("file", "reason"):
            val = entry.get(field)
            if not (isinstance(val, str) and val.strip()):
                violations.append(f"{rel_path}: local_patches[{idx}] missing non-empty string `{field}`")
    return violations


def _ast_call_name(call: ast.Call) -> tuple[str | None, str | None]:
    func = call.func
    if isinstance(func, ast.Name):
        return None, func.id
    if isinstance(func, ast.Attribute):
        owner = func.value.id if isinstance(func.value, ast.Name) else None
        return owner, func.attr
    return None, None


def _find_uncached_per_request_sqlite_ddl_violations(macapp_root: Path) -> list[str]:
    """Flag non-`__init__` Python helpers that open `sqlite3.connect` and run DDL without a schema cache."""
    parsed, violations = _parse_macapp_python_asts(macapp_root)
    cached_schema_helpers: set[str] = set()
    for _path, tree in parsed:
        for node in ast.walk(tree):
            if (
                isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef))
                and _SCHEMA_HELPER_NAME_RE.match(node.name)
                and _ast_has_schema_ready_cache(node)
            ):
                cached_schema_helpers.add(node.name)

    for path, tree in parsed:
        rel = str(path.relative_to(macapp_root))
        for node in ast.walk(tree):
            if not isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
                continue
            if node.name == "__init__":
                continue
            opens_sqlite = False
            uncached_ddl_calls: list[str] = []
            for sub in ast.walk(node):
                if not isinstance(sub, ast.Call):
                    continue
                owner, name = _ast_call_name(sub)
                if owner == "sqlite3" and name == "connect":
                    opens_sqlite = True
                elif name == "executescript":
                    uncached_ddl_calls.append("executescript()")
                elif name and _SCHEMA_HELPER_NAME_RE.match(name) and name not in cached_schema_helpers:
                    uncached_ddl_calls.append(f"{name}()")
            if opens_sqlite and uncached_ddl_calls and not _ast_has_schema_ready_cache(node):
                joined = ", ".join(sorted(set(uncached_ddl_calls)))
                violations.append(
                    f"{rel}:{node.lineno}: {node.name}() opens sqlite3.connect() and invokes {joined} "
                    "without an in-process *_SCHEMA_READY* cache (CODING_STANDARDS.md §2)"
                )
    return violations


def _find_runtime_momo_choices_flat_regex_violations(runtime_root: Path) -> list[str]:
    """Forbid flat regex parsing of `momo-choices` fenced blocks inside `Apps/MacApp/Runtime/`."""
    if not runtime_root.is_dir():
        return []
    re_methods = frozenset({"compile", "search", "finditer", "findall", "sub", "match"})
    violations: list[str] = []
    for path in sorted(runtime_root.rglob("*.py")):
        if "__pycache__" in path.parts or path.name.startswith("test_"):
            continue
        rel = str(path.relative_to(runtime_root))
        try:
            tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
        except SyntaxError as exc:
            violations.append(f"{rel}: syntax error ({exc})")
            continue
        for node in ast.walk(tree):
            if not isinstance(node, ast.Call):
                continue
            owner, name = _ast_call_name(node)
            if owner != "re" or name not in re_methods or not node.args:
                continue
            first_arg = node.args[0]
            if not (isinstance(first_arg, ast.Constant) and isinstance(first_arg.value, str)):
                continue
            pattern = first_arg.value
            if (
                "momo-choices" in pattern.lower()
                and _FENCE_TOKEN_IN_REGEX_RE.search(pattern)
                and _MULTILINE_BODY_IN_REGEX_RE.search(pattern)
            ):
                violations.append(
                    f"{rel}:{node.lineno}: flat regex matches fenced momo-choices blocks; "
                    "use a CommonMark line-level block scanner verified against marked.js (CODING_STANDARDS.md §6)"
                )
    return violations


def _strip_js_comments(source: str) -> str:
    """Strip JS/TS `//` and `/* ... */` comments outside string literals while preserving strings."""
    out: list[str] = []
    i = 0
    n = len(source)
    while i < n:
        ch = source[i]
        if ch in ("'", '"', "`"):
            quote = ch
            out.append(ch)
            i += 1
            while i < n:
                if source[i] == "\\" and i + 1 < n:
                    out.append(source[i : i + 2])
                    i += 2
                    continue
                out.append(source[i])
                if source[i] == quote:
                    i += 1
                    break
                i += 1
            continue
        if ch == "/" and i + 1 < n and source[i + 1] == "/":
            nl = source.find("\n", i + 2)
            i = n if nl == -1 else nl
            continue
        if ch == "/" and i + 1 < n and source[i + 1] == "*":
            end = source.find("*/", i + 2)
            i = n if end == -1 else end + 2
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def _ast_extract_assigned_string_set(
    source: str,
    var_name: str,
    *,
    func_name: str | None = None,
) -> set[str] | None:
    """Extract string literals assigned to `var_name`, returning `None` on syntax error or missing symbol."""
    try:
        tree = ast.parse(source)
    except SyntaxError:
        return None
    scopes: list[ast.AST] = []
    if func_name is not None:
        for node in ast.walk(tree):
            if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and node.name == func_name:
                scopes.append(node)
    else:
        scopes.append(tree)

    def _collect(expr: ast.AST) -> set[str]:
        found: set[str] = set()
        if isinstance(expr, (ast.Set, ast.List, ast.Tuple)):
            for elt in expr.elts:
                if isinstance(elt, ast.Constant) and isinstance(elt.value, str):
                    found.add(elt.value)
                elif isinstance(elt, ast.Tuple) and elt.elts:
                    first = elt.elts[0]
                    if isinstance(first, ast.Constant) and isinstance(first.value, str):
                        found.add(first.value)
        elif isinstance(expr, ast.Call):
            _, cname = _ast_call_name(expr)
            if cname in ("set", "frozenset", "tuple", "list") and expr.args:
                found.update(_collect(expr.args[0]))
        return found

    found_assignment = False
    result: set[str] = set()
    for scope in scopes:
        for node in ast.walk(scope):
            if isinstance(node, ast.Assign):
                if any(isinstance(t, ast.Name) and t.id == var_name for t in node.targets):
                    found_assignment = True
                    result.update(_collect(node.value))
            elif isinstance(node, ast.AnnAssign):
                if isinstance(node.target, ast.Name) and node.target.id == var_name and node.value is not None:
                    found_assignment = True
                    result.update(_collect(node.value))
    return result if found_assignment else None


def _extract_js_momo_memory_hot_files(source: str) -> tuple[set[str], set[str]]:
    """Extract `(read_md_files, vault_excluded_upper)` from `momoMemoryPromptBlock` ignoring comments."""
    m_fn = re.search(r"\bfunction\s+momoMemoryPromptBlock\s*\(", source)
    if not m_fn:
        return set(), set()
    # Skip balanced parameter list `(options: { ... } = {})` so TypeScript object types don't fool `{` matching.
    i = m_fn.end() - 1
    n = len(source)
    depth = 0
    while i < n:
        ch = source[i]
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                i += 1
                break
        i += 1
    brace_idx = source.find("{", i)
    if brace_idx == -1:
        return set(), set()
    extracted = _extract_brace_block(source, brace_idx)
    if not extracted:
        return set(), set()
    body = _strip_js_comments(extracted[0])
    read_files = {
        m.group(2)
        for m in re.finditer(r"""\breadMd\s*\(\s*(['"])([^'"]+\.md)\1""", body)
    }
    excluded_upper: set[str] = set()
    m_excl = re.search(
        r"""\[([^\]]+)\]\s*\.\s*includes\s*\(\s*entry\.name\.toUpperCase\s*\(\s*\)\s*\)""",
        body,
        re.DOTALL,
    )
    if m_excl:
        excluded_upper.update(
            m.group(2).upper()
            for m in re.finditer(r"""(['"])([^'"]+\.md)\1""", m_excl.group(1), re.IGNORECASE)
        )
    return read_files, excluded_upper


def _find_list_learned_preferences_read_only_violations(
    store_source: str,
    daily_review_source: str,
    facade_source: str | None = None,
) -> list[str]:
    """AST-verify `list_learned_preferences` is strictly read-only and Dream never calls `mark_feedback_distilled`."""
    violations: list[str] = []
    forbidden_calls = frozenset({
        "sync_user_markdown_deletions",
        "archive_stale_rules",
        "run_idle_maintenance",
        "mark_feedback_distilled",
        "_upsert_rule_in_markdown",
        "_upsert_rule_in_markdown_detailed",
        "_remove_rule_from_markdown",
        "executescript",
    })
    write_sql_re = re.compile(r"^\s*(?:INSERT|UPDATE|DELETE|CREATE|ALTER|DROP|REPLACE)\b", re.IGNORECASE)

    try:
        store_tree = ast.parse(store_source)
    except SyntaxError as exc:
        return [f"chat_feedback_store.py syntax error: {exc}"]

    fn_node: ast.FunctionDef | ast.AsyncFunctionDef | None = None
    for node in ast.walk(store_tree):
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and node.name == "list_learned_preferences":
            fn_node = node
            break
    if fn_node is None:
        violations.append("Missing def list_learned_preferences(...) in chat_feedback_store.py")
    else:
        saw_open_db = False
        for sub in ast.walk(fn_node):
            if not isinstance(sub, ast.Call):
                continue
            _, cname = _ast_call_name(sub)
            if cname in forbidden_calls:
                violations.append(f"list_learned_preferences() must not call write helper {cname}()")
            if cname == "_open_conversation_db":
                saw_open_db = True
                ro_kw = next((kw for kw in sub.keywords if kw.arg == "readonly"), None)
                if ro_kw is None or not (isinstance(ro_kw.value, ast.Constant) and ro_kw.value.value is True):
                    violations.append("list_learned_preferences() must open conversation DB strictly with readonly=True")
            if cname == "execute" and sub.args:
                arg0 = sub.args[0]
                if isinstance(arg0, ast.Constant) and isinstance(arg0.value, str) and write_sql_re.match(arg0.value):
                    violations.append("list_learned_preferences() must not execute write SQL statements")
        if not saw_open_db:
            violations.append("list_learned_preferences() must open conversation DB via _open_conversation_db(..., readonly=True)")

    try:
        daily_tree = ast.parse(daily_review_source)
        for sub in ast.walk(daily_tree):
            if isinstance(sub, ast.Call):
                _, cname = _ast_call_name(sub)
                if cname == "mark_feedback_distilled":
                    violations.append("daily_review.py must not call mark_feedback_distilled() (single-writer FeedbackConsolidator)")
                    break
    except SyntaxError as exc:
        violations.append(f"daily_review.py syntax error: {exc}")

    if facade_source is not None:
        try:
            facade_tree = ast.parse(facade_source)
            reexported = False
            for node in ast.walk(facade_tree):
                if isinstance(node, ast.ImportFrom) and node.module == "chat_feedback_store":
                    if any(alias.name == "list_learned_preferences" for alias in node.names):
                        reexported = True
                        break
                if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and node.name == "list_learned_preferences":
                    reexported = True
                    break
            if not reexported:
                violations.append("chat_feedback.py must re-export list_learned_preferences from chat_feedback_store")
        except SyntaxError as exc:
            violations.append(f"chat_feedback.py syntax error: {exc}")
    return violations


def _parse_js_int_literal(raw: str) -> int | None:
    token = raw.strip().replace("_", "")
    if not token:
        return None
    if not re.fullmatch(r"\d+(?:\.\d+)?(?:[eE][+-]?\d+)?", token):
        return None
    try:
        val = float(token)
    except ValueError:
        return None
    if not val.is_integer():
        return None
    return int(val)


def _find_proactive_preferences_budget_violations(
    sources_py: str,
    store_py: str,
    agy_gw_py: str,
    sa_sessions_ts: str | None = None,
    sa_index_js: str | None = None,
    life_pulse_py: str | None = None,
    memory_review_py: str | None = None,
    morning_briefing_py: str | None = None,
) -> list[str]:
    """AST/code-verify PROACTIVE_PREFERENCES.md read/write/prompt hot budgets align on PROACTIVE_PREFERENCES_HOT_MAX_CHARS == 5000."""
    expected_budget = 5000
    violations: list[str] = []

    try:
        src_tree = ast.parse(sources_py, filename="chat_feedback_sources.py")
    except SyntaxError as exc:
        return [f"chat_feedback_sources.py syntax error: {exc}"]
    budget_val: int | None = None
    for node in src_tree.body:
        if isinstance(node, ast.Assign):
            if any(isinstance(t, ast.Name) and t.id == "PROACTIVE_PREFERENCES_HOT_MAX_CHARS" for t in node.targets):
                budget_val = _eval_int_ast(node.value)
        elif (
            isinstance(node, ast.AnnAssign)
            and isinstance(node.target, ast.Name)
            and node.target.id == "PROACTIVE_PREFERENCES_HOT_MAX_CHARS"
            and node.value is not None
        ):
            budget_val = _eval_int_ast(node.value)
    if budget_val != expected_budget:
        violations.append(
            f"chat_feedback_sources.py: PROACTIVE_PREFERENCES_HOT_MAX_CHARS must be {expected_budget}, got {budget_val!r}"
        )

    try:
        store_tree = ast.parse(store_py, filename="chat_feedback_store.py")
    except SyntaxError as exc:
        violations.append(f"chat_feedback_store.py syntax error: {exc}")
        store_tree = None
    if store_tree is not None:
        imported_const = any(
            isinstance(n, ast.ImportFrom)
            and n.module == "chat_feedback_sources"
            and any(a.name == "PROACTIVE_PREFERENCES_HOT_MAX_CHARS" for a in n.names)
            for n in ast.walk(store_tree)
        )
        if not imported_const:
            violations.append(
                "chat_feedback_store.py must import PROACTIVE_PREFERENCES_HOT_MAX_CHARS from chat_feedback_sources"
            )
        upsert_fn = _find_func_ast(store_tree, "_upsert_rule_in_markdown_detailed")
        if upsert_fn is None:
            violations.append("chat_feedback_store.py: missing _upsert_rule_in_markdown_detailed")
        else:
            uses_shared_const = False
            for sub in ast.walk(upsert_fn):
                if not isinstance(sub, ast.Call):
                    continue
                _, cname = _ast_call_name(sub)
                if cname != "_enforce_hot_section_budget":
                    continue
                max_kw = next((kw.value for kw in sub.keywords if kw.arg == "max_chars"), None)
                if isinstance(max_kw, ast.Name) and max_kw.id == "PROACTIVE_PREFERENCES_HOT_MAX_CHARS":
                    uses_shared_const = True
                elif max_kw is not None and _eval_int_ast(max_kw) is not None:
                    violations.append(
                        f"chat_feedback_store.py: _enforce_hot_section_budget must not hardcode integer max_chars={_eval_int_ast(max_kw)}"
                    )
            if not uses_shared_const:
                violations.append(
                    "chat_feedback_store.py: _upsert_rule_in_markdown_detailed must pass max_chars=PROACTIVE_PREFERENCES_HOT_MAX_CHARS to _enforce_hot_section_budget"
                )

    try:
        agy_tree = ast.parse(agy_gw_py, filename="backends/agy/gateway.py")
    except SyntaxError as exc:
        violations.append(f"backends/agy/gateway.py syntax error: {exc}")
        agy_tree = None
    if agy_tree is not None:
        snap_fn = None
        for node in ast.walk(agy_tree):
            if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and node.name == "_read_memory_snapshot_parts":
                snap_fn = node
                break
        if snap_fn is None:
            violations.append("backends/agy/gateway.py: missing _read_memory_snapshot_parts")
        else:
            agy_imported = any(
                isinstance(n, ast.ImportFrom)
                and n.module in ("chat_feedback", "chat_feedback_sources")
                and any(a.name == "PROACTIVE_PREFERENCES_HOT_MAX_CHARS" for a in n.names)
                for n in ast.walk(agy_tree)
            )
            if not agy_imported:
                violations.append(
                    "backends/agy/gateway.py must import PROACTIVE_PREFERENCES_HOT_MAX_CHARS from chat_feedback"
                )
            matched_pref_spec = False
            for sub in ast.walk(snap_fn):
                if isinstance(sub, ast.Assign) and any(
                    isinstance(t, ast.Name) and t.id == "core_specs" for t in sub.targets
                ):
                    if isinstance(sub.value, (ast.Tuple, ast.List)):
                        for elt in sub.value.elts:
                            if (
                                isinstance(elt, ast.Tuple)
                                and len(elt.elts) >= 2
                                and isinstance(elt.elts[0], ast.Constant)
                                and elt.elts[0].value == "PROACTIVE_PREFERENCES.md"
                            ):
                                matched_pref_spec = True
                                budget_expr = elt.elts[1]
                                if not (
                                    isinstance(budget_expr, ast.Name)
                                    and budget_expr.id == "PROACTIVE_PREFERENCES_HOT_MAX_CHARS"
                                ):
                                    violations.append(
                                        "backends/agy/gateway.py: core_specs PROACTIVE_PREFERENCES.md budget must reference PROACTIVE_PREFERENCES_HOT_MAX_CHARS (5000), not a separate literal"
                                    )
            if not matched_pref_spec:
                violations.append(
                    "backends/agy/gateway.py: core_specs missing PROACTIVE_PREFERENCES.md entry in _read_memory_snapshot_parts"
                )

    for label, js_src in (
        ("Vendor/SuperAgent/src/app/sessions.ts", sa_sessions_ts),
        ("Vendor/SuperAgent/lib/index.js", sa_index_js),
    ):
        if js_src is None:
            continue
        cleaned = _strip_js_comments(js_src)
        matches = list(
            re.finditer(
                r"""\breadMd\s*\(\s*['"]PROACTIVE_PREFERENCES\.md['"]\s*,\s*([^)]+)\)""",
                cleaned,
            )
        )
        if not matches:
            violations.append(
                f"{label}: missing readMd('PROACTIVE_PREFERENCES.md', {expected_budget}) call"
            )
        else:
            for m in matches:
                parsed_num = _parse_js_int_literal(m.group(1))
                if parsed_num != expected_budget:
                    violations.append(
                        f"{label}: readMd('PROACTIVE_PREFERENCES.md', ...) budget must be {expected_budget}, got {m.group(1).strip()!r}"
                    )

    if life_pulse_py is not None:
        try:
            lp_tree = ast.parse(life_pulse_py, filename="life_pulse.py")
        except SyntaxError as exc:
            violations.append(f"life_pulse.py syntax error: {exc}")
            lp_tree = None
        if lp_tree is not None:
            lp_imported = any(
                isinstance(n, ast.ImportFrom)
                and n.module in ("chat_feedback", "chat_feedback_sources")
                and any(a.name == "PROACTIVE_PREFERENCES_HOT_MAX_CHARS" for a in n.names)
                for n in ast.walk(lp_tree)
            )
            if not lp_imported:
                violations.append(
                    "life_pulse.py must import PROACTIVE_PREFERENCES_HOT_MAX_CHARS from chat_feedback_sources"
                )
            read_fn = _find_func_ast(lp_tree, "_read_proactive_preferences")
            if read_fn is None:
                violations.append("life_pulse.py: missing _read_proactive_preferences")
            else:
                uses_shared_slice = False
                for sub in ast.walk(read_fn):
                    if isinstance(sub, ast.Subscript) and isinstance(sub.slice, ast.Slice):
                        upper = sub.slice.upper
                        if isinstance(upper, ast.Name) and upper.id == "PROACTIVE_PREFERENCES_HOT_MAX_CHARS":
                            uses_shared_slice = True
                        elif upper is not None and _eval_int_ast(upper) is not None:
                            violations.append(
                                f"life_pulse.py: _read_proactive_preferences must not hardcode slice [: {_eval_int_ast(upper)}]"
                            )
                if not uses_shared_slice:
                    violations.append(
                        "life_pulse.py: _read_proactive_preferences must slice using PROACTIVE_PREFERENCES_HOT_MAX_CHARS (5000)"
                    )

    if memory_review_py is not None:
        try:
            mr_tree = ast.parse(memory_review_py, filename="memory_review.py")
        except SyntaxError as exc:
            violations.append(f"memory_review.py syntax error: {exc}")
            mr_tree = None
        if mr_tree is not None:
            dream_val: ast.AST | None = None
            for node in mr_tree.body:
                if isinstance(node, ast.Assign) and any(
                    isinstance(t, ast.Name) and t.id == "DREAM_INSTRUCTION" for t in node.targets
                ):
                    dream_val = node.value
                elif (
                    isinstance(node, ast.AnnAssign)
                    and isinstance(node.target, ast.Name)
                    and node.target.id == "DREAM_INSTRUCTION"
                    and node.value is not None
                ):
                    dream_val = node.value
            if dream_val is None:
                violations.append("memory_review.py: missing DREAM_INSTRUCTION")
            else:
                rendered = ""
                if isinstance(dream_val, ast.Constant) and isinstance(dream_val.value, str):
                    rendered = dream_val.value
                elif isinstance(dream_val, ast.JoinedStr):
                    parts: list[str] = []
                    for part in dream_val.values:
                        if isinstance(part, ast.Constant) and isinstance(part.value, str):
                            parts.append(part.value)
                        elif isinstance(part, ast.FormattedValue) and isinstance(part.value, ast.Name):
                            if part.value.id == "PROACTIVE_PREFERENCES_HOT_MAX_CHARS":
                                parts.append(str(expected_budget if budget_val is None else budget_val))
                            elif part.value.id == "LEARNINGS_HOT_MAX_CHARS":
                                parts.append("1200")
                            else:
                                parts.append(f"{{{part.value.id}}}")
                    rendered = "".join(parts)
                m_dream = re.search(r"PROACTIVE_PREFERENCES\.md[^。\n]{0,16}?(\d+)\s*字内", rendered)
                if m_dream is None:
                    violations.append(
                        f"memory_review.py: DREAM_INSTRUCTION must state PROACTIVE_PREFERENCES.md {expected_budget} 字内 budget"
                    )
                elif int(m_dream.group(1)) != expected_budget:
                    violations.append(
                        f"memory_review.py: DREAM_INSTRUCTION PROACTIVE_PREFERENCES.md budget must be {expected_budget}, got {m_dream.group(1)}"
                    )

    if morning_briefing_py is not None:
        try:
            mb_tree = ast.parse(morning_briefing_py, filename="morning_briefing.py")
        except SyntaxError as exc:
            violations.append(f"morning_briefing.py syntax error: {exc}")
            mb_tree = None
        if mb_tree is not None:
            mb_imported = any(
                isinstance(n, ast.ImportFrom)
                and n.module in ("chat_feedback", "chat_feedback_sources")
                and any(a.name == "PROACTIVE_PREFERENCES_HOT_MAX_CHARS" for a in n.names)
                for n in ast.walk(mb_tree)
            )
            if not mb_imported:
                violations.append(
                    "morning_briefing.py must import PROACTIVE_PREFERENCES_HOT_MAX_CHARS from chat_feedback_sources"
                )
            matched_assign = False
            for sub in ast.walk(mb_tree):
                if isinstance(sub, ast.Assign) and any(
                    isinstance(t, ast.Name) and t.id == "proactive_prefs" for t in sub.targets
                ):
                    if isinstance(sub.value, ast.Subscript) and isinstance(sub.value.slice, ast.Slice):
                        matched_assign = True
                        upper = sub.value.slice.upper
                        if not (isinstance(upper, ast.Name) and upper.id == "PROACTIVE_PREFERENCES_HOT_MAX_CHARS"):
                            violations.append(
                                "morning_briefing.py: proactive_prefs slice must use PROACTIVE_PREFERENCES_HOT_MAX_CHARS (5000), not a hardcoded literal"
                            )
            if not matched_assign:
                violations.append(
                    "morning_briefing.py: missing proactive_prefs slice referencing PROACTIVE_PREFERENCES_HOT_MAX_CHARS"
                )

    return violations


def _extract_js_ignored_events(source: str) -> tuple[set[str], bool]:
    """Parse `IGNORED_EVENTS = new Set([...])` members and android platform marker from `android-bridge.js`."""
    cleaned = _strip_js_comments(source)
    m_set = re.search(
        r"\bIGNORED_EVENTS\s*=\s*new\s+Set\s*\(\s*\[([^\]]*)\]\s*\)",
        cleaned,
        re.DOTALL,
    )
    events: set[str] = set()
    if m_set:
        events = {
            m.group(2)
            for m in re.finditer(r"""(['"])([^'"]+)\1""", m_set.group(1))
        }
    has_platform = re.search(
        r"""dataset\.platform\s*=\s*(['"])android\1""",
        cleaned,
    ) is not None
    return events, has_platform


def check(condition: bool, message: str) -> None:
    if not condition:
        FAILURES.append(message)


_SENSITIVE_DATA_VAR_NAMES = frozenset({
    "data",
    "_data",
    "data_dir",
    "_data_dir",
    "agent_data",
    "_agent_data",
    "momo_data",
    "_momo_data",
})
_SENSITIVE_DATA_ATTR_NAMES = frozenset({"data", "data_dir", "_data", "_data_dir"})


def _ast_references_data_root(node: ast.AST, tainted_vars: frozenset[str] = frozenset()) -> bool:
    for sub in ast.walk(node):
        if isinstance(sub, ast.Name) and (sub.id in _SENSITIVE_DATA_VAR_NAMES or sub.id in tainted_vars):
            return True
        if isinstance(sub, ast.Attribute) and sub.attr in _SENSITIVE_DATA_ATTR_NAMES:
            return True
    return False


def _extract_assigned_names(target: ast.AST) -> list[str]:
    names: list[str] = []
    if isinstance(target, ast.Name):
        names.append(target.id)
    elif isinstance(target, (ast.Tuple, ast.List)):
        for elt in target.elts:
            names.extend(_extract_assigned_names(elt))
    elif isinstance(target, ast.Starred):
        names.extend(_extract_assigned_names(target.value))
    return names


def _walk_without_nested_stmts(node: ast.AST):
    yield node
    for child in ast.iter_child_nodes(node):
        if isinstance(child, ast.stmt):
            continue
        yield from _walk_without_nested_stmts(child)


def _ast_extract_module_string_sets(
    tree: ast.Module,
    names: set[str] | frozenset[str],
) -> dict[str, set[str] | None]:
    """Strictly extract module-level string-set definitions for `names`.

    Supports plain set/list/tuple literals, `frozenset(...)`/`set(...)`/`tuple(...)`/`list(...)`,
    `|` unions, chained assignments, and top-level `|=` updates. Any missing, unparseable,
    dynamically computed, conditionally reassigned, or in-place mutated symbol maps to `None`
    (never silently defaulting to `set()`).
    """
    resolved: dict[str, set[str] | None] = {}

    def _eval_set_expr(expr: ast.AST | None) -> set[str] | None:
        if expr is None:
            return None
        if isinstance(expr, (ast.Set, ast.List, ast.Tuple)):
            out: set[str] = set()
            for elt in expr.elts:
                if not (isinstance(elt, ast.Constant) and isinstance(elt.value, str)):
                    return None
                out.add(elt.value)
            return out
        if isinstance(expr, ast.Call):
            owner, cname = _ast_call_name(expr)
            if owner is not None or cname not in ("frozenset", "set", "tuple", "list") or expr.keywords:
                return None
            return set() if not expr.args else (_eval_set_expr(expr.args[0]) if len(expr.args) == 1 else None)
        if isinstance(expr, ast.BinOp) and isinstance(expr.op, ast.BitOr):
            left, right = _eval_set_expr(expr.left), _eval_set_expr(expr.right)
            return None if left is None or right is None else (left | right)
        if isinstance(expr, ast.Name) and resolved.get(expr.id) is not None:
            return set(resolved[expr.id])
        return None

    def _invalidate_nested_mutations(stmts: list[ast.stmt]) -> None:
        for stmt in stmts:
            if isinstance(stmt, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                continue
            for name, _ in _iter_name_assignments(stmt):
                resolved[name] = None
            if isinstance(stmt, ast.AugAssign) and isinstance(stmt.target, ast.Name):
                resolved[stmt.target.id] = None
            for sub in _walk_without_nested_defs(stmt):
                if isinstance(sub, ast.Call):
                    owner, method = _ast_call_name(sub)
                    if owner is not None and method in _SET_MUTATING_METHODS:
                        resolved[owner] = None
            for block in _iter_child_stmt_blocks(stmt):
                _invalidate_nested_mutations(block)

    for node in tree.body:
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            continue
        assigned = list(_iter_name_assignments(node))
        if assigned:
            val = _eval_set_expr(assigned[0][1])
            for target_name, _ in assigned:
                resolved[target_name] = None if val is None else set(val)
        elif isinstance(node, ast.AugAssign) and isinstance(node.target, ast.Name):
            cur = resolved.get(node.target.id)
            rhs = _eval_set_expr(node.value) if isinstance(node.op, ast.BitOr) else None
            resolved[node.target.id] = (cur | rhs) if cur is not None and rhs is not None else None
        else:
            for sub in _walk_without_nested_defs(node):
                if isinstance(sub, ast.Call):
                    owner, method = _ast_call_name(sub)
                    if owner is not None and method in _SET_MUTATING_METHODS:
                        resolved[owner] = None
            for block in _iter_child_stmt_blocks(node):
                _invalidate_nested_mutations(block)

    return {name: resolved.get(name) for name in names}


def _find_agy_chat_router_isolation_violations(
    gateway_src: str,
    policies_src: str,
    mcp_bridge_src: str,
) -> list[str]:
    """AST-based check enforcing AGY's two-tier Chat Router + concurrent Chat Worker isolation."""
    violations: list[str] = []
    try:
        gw_ast = ast.parse(gateway_src, filename="gateway.py")
        pol_ast = ast.parse(policies_src, filename="policies.py")
        mcp_ast = ast.parse(mcp_bridge_src, filename="mcp_bridge.py")
    except SyntaxError as exc:
        return [f"AGY chat router isolation syntax error: {exc}"]

    # 1. policies.py: CHAT_ROUTER_MCP_TOOLS, WORKER_MCP_TOOLS, and every non-router capability set must be explicitly
    #    parsed as non-empty string sets (never silently defaulted to `set()`) and stay strictly disjoint.
    _non_router_sets = {
        "MOMO_MCP_WRITE_TOOLS",
        "MOMO_MCP_READONLY_TOOLS",
        "MOMO_MCP_NETWORK_READ_TOOLS",
        "DREAM_MCP_READ_TOOLS",
    }
    extracted_sets = _ast_extract_module_string_sets(
        pol_ast, {"CHAT_ROUTER_MCP_TOOLS", "WORKER_MCP_TOOLS"} | _non_router_sets
    )
    router_tools_val = extracted_sets["CHAT_ROUTER_MCP_TOOLS"]
    worker_tools_val = extracted_sets["WORKER_MCP_TOOLS"]
    missing_non_router = sorted(name for name in _non_router_sets if not extracted_sets.get(name))
    if not router_tools_val or not {"momo_dispatch_worker", "momo_attach_worker", "momo_manage_worker"}.issubset(router_tools_val):
        violations.append("backends/agy/policies.py: CHAT_ROUTER_MCP_TOOLS must declare momo_dispatch_worker, momo_attach_worker, and momo_manage_worker")
    if not worker_tools_val or "momo_complete_task" not in worker_tools_val:
        violations.append("backends/agy/policies.py: WORKER_MCP_TOOLS must declare momo_complete_task as a non-empty literal string set")
    if missing_non_router:
        violations.append(
            f"backends/agy/policies.py: non-router capability tool sets must be declared as non-empty literal string sets (missing/empty: {missing_non_router})"
        )
    else:
        non_router_tools_val: set[str] = set().union(*(extracted_sets[name] or set() for name in _non_router_sets))
        if router_tools_val and (router_tools_val & (non_router_tools_val | (worker_tools_val or set()))):
            violations.append("backends/agy/policies.py: CHAT_ROUTER_MCP_TOOLS must remain strictly disjoint from read/write/network/Dream/worker tools")
        if worker_tools_val and (worker_tools_val & non_router_tools_val):
            violations.append("backends/agy/policies.py: WORKER_MCP_TOOLS must remain strictly disjoint from generic read/write/network/Dream tools")

    # 2. gateway.py: warm Chat Router client must disable --dangerously-skip-permissions.
    fn_warm_chat = _find_func_ast(gw_ast, "_ensure_warm_chat_client", class_name="AgyGateway")
    if fn_warm_chat is None or not _ast_has_call(
        fn_warm_chat,
        "_make_client",
        required_keywords={"dangerously_skip_permissions": False},
        attr_only=True,
    ):
        violations.append(
            "backends/agy/gateway.py: _ensure_warm_chat_client must launch Chat Router with dangerously_skip_permissions=False"
        )

    # 3. gateway.py: _dispatch_chat_trigger must enforce McpOnlyPolicy(CHAT_ROUTER_MCP_TOOLS) and router_only MCP scope (never AllowAllPolicy).
    fn_dispatch_chat = _find_func_ast(gw_ast, "_dispatch_chat_trigger", class_name="AgyGateway")
    if (
        fn_dispatch_chat is None
        or not _ast_has_call(fn_dispatch_chat, "McpOnlyPolicy")
        or not _ast_references_ident(fn_dispatch_chat, "CHAT_ROUTER_MCP_TOOLS")
        or not _ast_has_call(fn_dispatch_chat, "_mcp_servers", required_keywords={"router_only": True}, attr_only=True)
        or _ast_has_call(fn_dispatch_chat, "AllowAllPolicy")
    ):
        violations.append(
            "backends/agy/gateway.py: _dispatch_chat_trigger must scope Chat Router with McpOnlyPolicy(CHAT_ROUTER_MCP_TOOLS) and _mcp_servers(router_only=True), never AllowAllPolicy()"
        )

    # 4. gateway.py: both _mcp_dispatch_chat_worker and _mcp_attach_chat_worker must emit immediate 'acknowledgement'.
    def _has_ack_deliver_call(fn_node: ast.AST | None) -> bool:
        if fn_node is None:
            return False
        for node in ast.walk(fn_node):
            if (
                isinstance(node, ast.Call)
                and isinstance(node.func, ast.Attribute)
                and node.func.attr == "_deliver_outbound"
                and node.args
                and isinstance(node.args[0], ast.Dict)
            ):
                for k, v in zip(node.args[0].keys, node.args[0].values):
                    if (
                        isinstance(k, ast.Constant)
                        and k.value == "kind"
                        and isinstance(v, ast.Constant)
                        and v.value == "acknowledgement"
                    ):
                        return True
        return False

    fn_mcp_dispatch = _find_func_ast(gw_ast, "_mcp_dispatch_chat_worker", class_name="AgyGateway")
    fn_mcp_attach = _find_func_ast(gw_ast, "_mcp_attach_chat_worker", class_name="AgyGateway")
    if (
        fn_mcp_dispatch is None
        or not _has_ack_deliver_call(fn_mcp_dispatch)
        or not _ast_has_call(fn_mcp_dispatch, "_run_chat_worker", attr_only=True)
    ):
        violations.append(
            "backends/agy/gateway.py: _mcp_dispatch_chat_worker must immediately deliver 'acknowledgement' via _deliver_outbound and spawn _run_chat_worker"
        )
    if fn_mcp_attach is None or not _has_ack_deliver_call(fn_mcp_attach):
        violations.append(
            "backends/agy/gateway.py: _mcp_attach_chat_worker must immediately deliver 'acknowledgement' via _deliver_outbound"
        )

    # 5. gateway.py: _run_chat_worker must use dedicated _chat_worker_sem, route completions through Main Agent Handoff
    #    (_process_worker_handoff under _main_session_lock with DenyAllPolicy), and preserve isolated worktree scoping.
    fn_chat_worker = _find_func_ast(gw_ast, "_run_chat_worker", class_name="AgyGateway")
    fn_handoff = _find_func_ast(gw_ast, "_process_worker_handoff", class_name="AgyGateway")
    fn_deliver_segmented = _find_func_ast(gw_ast, "_deliver_segmented_reply", class_name="AgyGateway")
    has_handoff_delivery = bool(
        fn_handoff is not None
        and _ast_references_ident(fn_handoff, "_main_session_lock")
        and _ast_has_call(fn_handoff, "DenyAllPolicy")
        and _ast_has_call(fn_handoff, "_deliver_segmented_reply", attr_only=True)
        and not _ast_has_call(fn_handoff, "_deliver_segmented_reply", required_kw_names={"delivery_cwd"}, attr_only=True)
        and fn_deliver_segmented is not None
        and _ast_has_call(fn_deliver_segmented, "_deliver_outbound", attr_only=True)
    )
    has_chat_worker_delivery = bool(
        fn_chat_worker is not None
        and (
            _ast_has_call(fn_chat_worker, "_deliver_outbound", attr_only=True)
            or _ast_has_call(fn_chat_worker, "_enqueue_worker_handoff", attr_only=True)
            or _ast_has_call(fn_chat_worker, "_process_worker_handoff", attr_only=True)
            or (
                _ast_has_call(fn_chat_worker, "_deliver_segmented_reply", attr_only=True)
                and fn_deliver_segmented is not None
                and _ast_has_call(fn_deliver_segmented, "_deliver_outbound", attr_only=True)
            )
        )
    )
    if (
        fn_chat_worker is None
        or not _ast_references_ident(fn_chat_worker, "_chat_worker_sem")
        or not has_chat_worker_delivery
        or not has_handoff_delivery
        or _ast_has_call(fn_chat_worker, "_deliver_outbound", required_kw_names={"delivery_cwd"}, attr_only=True)
        or _ast_has_call(fn_chat_worker, "_deliver_segmented_reply", required_kw_names={"delivery_cwd"}, attr_only=True)
    ):
        violations.append(
            "backends/agy/gateway.py: _run_chat_worker must guard concurrency with _chat_worker_sem, route completions through _process_worker_handoff (under _main_session_lock + DenyAllPolicy), and preserve isolated worktree scoping without delivery_cwd"
        )

    # 6. mcp_bridge.py: handle_mcp_jsonrpc must conditionally gate CHAT_ROUTER_MCP_TOOLS and router dispatch behind `if router_only:`.
    fn_handle_mcp = _find_func_ast(mcp_ast, "handle_mcp_jsonrpc")
    has_router_scope_branch = False
    has_router_dispatch_branch = False
    if fn_handle_mcp is not None:
        for node in ast.walk(fn_handle_mcp):
            if isinstance(node, ast.If) and _ast_references_ident(node.test, "router_only"):
                body_block = ast.Module(body=node.body, type_ignores=[])
                if _ast_references_ident(body_block, "CHAT_ROUTER_MCP_TOOLS") and _ast_references_ident(
                    body_block, "CHAT_ROUTER_MCP_TOOL_SPECS"
                ):
                    has_router_scope_branch = True
                if _ast_has_call(body_block, "_execute_router_mcp_tool", attr_only=True):
                    has_router_dispatch_branch = True
    if not has_router_scope_branch or not has_router_dispatch_branch:
        violations.append(
            "backends/agy/mcp_bridge.py: handle_mcp_jsonrpc must conditionally scope CHAT_ROUTER_MCP_TOOLS and _execute_router_mcp_tool behind `if router_only:`"
        )

    return violations


def _find_unsafe_add_dir_violations(source: str, rel: str) -> list[str]:
    """AST-based check ensuring `backends/agy/` never passes data roots via `add_dirs=` or `--add-dir`.

    Tracks bare sensitive data-dir names (`data`, `data_dir`, `agent_data`, `momo_data`),
    chained attribute accesses (`self.gateway.data`, `gw.data_dir`), intra-function local
    variable aliases (`dirs = (self.data,); ... add_dirs=dirs`), and raw `--add-dir` flags.
    """
    tree = ast.parse(source, filename=rel)
    docstring_ids: set[int] = set()
    for node in ast.walk(tree):
        if isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)) and node.body:
            first = node.body[0]
            if isinstance(first, ast.Expr) and isinstance(first.value, ast.Constant) and isinstance(first.value.value, str):
                docstring_ids.add(id(first.value))

    violations: list[str] = []
    is_acp_client = rel.endswith("/acp_client.py") or rel == "acp_client.py"

    def _is_add_dirs_target(target: ast.AST) -> bool:
        return (
            (isinstance(target, ast.Name) and target.id in ("add_dirs", "_add_dirs"))
            or (isinstance(target, ast.Attribute) and target.attr in ("add_dirs", "_add_dirs"))
        )

    def _inspect_block(stmts: list[ast.stmt], tainted: set[str]) -> None:
        for idx, stmt in enumerate(stmts):
            if isinstance(stmt, ast.ClassDef):
                _inspect_block(stmt.body, set())
                continue
            if isinstance(stmt, (ast.FunctionDef, ast.AsyncFunctionDef)):
                # Inherit outer tainted locals so closures aliasing outer data roots are caught too.
                _inspect_block(stmt.body, set(tainted))
                continue

            stmt_nodes = list(_walk_without_nested_stmts(stmt))
            cur_tainted = frozenset(tainted)

            # 1. Check `add_dirs=` keyword args, walrus aliases, and list `.append`/`.extend` tainting.
            for node in stmt_nodes:
                if isinstance(node, ast.NamedExpr) and _ast_references_data_root(node.value, cur_tainted):
                    tainted.add(node.target.id)
                    cur_tainted = frozenset(tainted)
                elif isinstance(node, ast.Call):
                    for kw in node.keywords:
                        if kw.arg == "add_dirs" and _ast_references_data_root(kw.value, cur_tainted):
                            lineno = getattr(kw, "lineno", node.lineno)
                            violations.append(
                                f"{rel}:L{lineno}: add_dirs= must NEVER reference data roots (exposes api-key/auth.json/.env)"
                            )
                    if (
                        isinstance(node.func, ast.Attribute)
                        and node.func.attr in ("append", "extend")
                        and isinstance(node.func.value, ast.Name)
                        and any(_ast_references_data_root(arg, cur_tainted) for arg in node.args)
                    ):
                        tainted.add(node.func.value.id)
                        cur_tainted = frozenset(tainted)

            # 2. Check direct assignments to `add_dirs`/`_add_dirs` AND propagate local aliases.
            if isinstance(stmt, ast.Assign):
                targets = [t for tgt in stmt.targets for t in (tgt.elts if isinstance(tgt, (ast.Tuple, ast.List)) else (tgt,))]
                rhs_tainted = _ast_references_data_root(stmt.value, cur_tainted)
                if rhs_tainted:
                    if any(_is_add_dirs_target(t) for t in targets):
                        violations.append(
                            f"{rel}:L{stmt.lineno}: assignment to add_dirs must NEVER reference data roots"
                        )
                    for tgt in stmt.targets:
                        tainted.update(_extract_assigned_names(tgt))
            elif isinstance(stmt, ast.AnnAssign) and stmt.value is not None:
                rhs_tainted = _ast_references_data_root(stmt.value, cur_tainted)
                if rhs_tainted:
                    if _is_add_dirs_target(stmt.target):
                        violations.append(
                            f"{rel}:L{stmt.lineno}: assignment to add_dirs must NEVER reference data roots"
                        )
                    tainted.update(_extract_assigned_names(stmt.target))
            elif isinstance(stmt, ast.AugAssign):
                rhs_tainted = _ast_references_data_root(stmt.value, cur_tainted)
                if rhs_tainted:
                    if _is_add_dirs_target(stmt.target):
                        violations.append(
                            f"{rel}:L{stmt.lineno}: assignment to add_dirs must NEVER reference data roots"
                        )
                    tainted.update(_extract_assigned_names(stmt.target))

            # 3. Check every non-docstring `"--add-dir"` literal in the statement (and paired next statement).
            add_dir_nodes = [
                n
                for n in stmt_nodes
                if isinstance(n, ast.Constant)
                and isinstance(n.value, str)
                and "--add-dir" in n.value
                and id(n) not in docstring_ids
            ]
            if add_dir_nodes:
                lineno = getattr(add_dir_nodes[0], "lineno", getattr(stmt, "lineno", 0))
                if not is_acp_client:
                    violations.append(
                        f"{rel}:L{lineno}: raw '--add-dir' literal outside acp_client.py is forbidden; use add_dirs=()"
                    )
                else:
                    next_stmt_nodes = list(_walk_without_nested_stmts(stmts[idx + 1])) if idx + 1 < len(stmts) else []
                    tainted_now = frozenset(tainted)
                    if any(_ast_references_data_root(n, tainted_now) for n in (*stmt_nodes, *next_stmt_nodes)):
                        violations.append(
                            f"{rel}:L{lineno}: '--add-dir' must NEVER pass data roots"
                        )

            # 4. Recurse into nested control-flow statement blocks sharing this scope's local taint set.
            for attr in ("body", "orelse", "finalbody"):
                sub = getattr(stmt, attr, None)
                if isinstance(sub, list) and sub and all(isinstance(x, ast.stmt) for x in sub):
                    _inspect_block(sub, tainted)
            if isinstance(stmt, ast.Try):
                for handler in stmt.handlers:
                    _inspect_block(handler.body, tainted)
            elif hasattr(ast, "Match") and isinstance(stmt, ast.Match):
                for case in stmt.cases:
                    _inspect_block(case.body, tainted)

    _inspect_block(tree.body, set())
    return violations


def _collect_docstring_ids(tree: ast.AST) -> set[int]:
    ids: set[int] = set()
    for node in ast.walk(tree):
        if isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)) and node.body:
            first = node.body[0]
            if isinstance(first, ast.Expr) and isinstance(first.value, ast.Constant) and isinstance(first.value.value, str):
                ids.add(id(first.value))
    return ids


def _find_class_ast(tree: ast.Module, class_name: str) -> ast.ClassDef | None:
    for node in tree.body:
        if isinstance(node, ast.ClassDef) and node.name == class_name:
            return node
    return None


def _find_func_ast(
    tree: ast.Module,
    func_name: str,
    *,
    class_name: str | None = None,
) -> ast.FunctionDef | ast.AsyncFunctionDef | None:
    body = tree.body
    if class_name is not None:
        cls = _find_class_ast(tree, class_name)
        if cls is None:
            return None
        body = cls.body
    for node in body:
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and node.name == func_name:
            return node
    return None


def _expr_contains_str_literal(expr: ast.AST, target: str) -> bool:
    if isinstance(expr, ast.Constant) and expr.value == target:
        return True
    if isinstance(expr, (ast.Tuple, ast.List, ast.Set)):
        return any(isinstance(elt, ast.Constant) and elt.value == target for elt in expr.elts)
    if isinstance(expr, ast.Call) and isinstance(expr.func, ast.Name) and expr.func.id in {"frozenset", "set", "tuple"}:
        return any(_expr_contains_str_literal(arg, target) for arg in expr.args)
    return False


def _ast_has_str_compare(node: ast.AST, target: str) -> bool:
    """Return True iff `node` performs an actual AST equality/membership compare against `target`."""
    for sub in ast.walk(node):
        if not isinstance(sub, ast.Compare):
            continue
        if not any(isinstance(op, (ast.Eq, ast.NotEq, ast.In, ast.NotIn)) for op in sub.ops):
            continue
        if _expr_contains_str_literal(sub.left, target) or any(
            _expr_contains_str_literal(comp, target) for comp in sub.comparators
        ):
            return True
    return False


def _ast_has_call(
    node: ast.AST,
    func_name: str,
    *,
    required_keywords: dict[str, object] | None = None,
    required_kw_names: set[str] | None = None,
    attr_only: bool = False,
) -> bool:
    for sub in ast.walk(node):
        if not isinstance(sub, ast.Call):
            continue
        matched = False
        if isinstance(sub.func, ast.Attribute) and sub.func.attr == func_name:
            matched = True
        elif not attr_only and isinstance(sub.func, ast.Name) and sub.func.id == func_name:
            matched = True
        if not matched:
            continue
        kw_map = {kw.arg: kw.value for kw in sub.keywords if kw.arg is not None}
        if required_kw_names and not required_kw_names.issubset(kw_map):
            continue
        if required_keywords:
            ok = True
            for k, expected in required_keywords.items():
                val_node = kw_map.get(k)
                if not (isinstance(val_node, ast.Constant) and val_node.value is expected):
                    ok = False
                    break
            if not ok:
                continue
        return True
    return False


def _ast_contains_non_docstring_str(node: ast.AST, needle: str) -> bool:
    doc_ids = _collect_docstring_ids(node)
    for sub in ast.walk(node):
        if (
            isinstance(sub, ast.Constant)
            and isinstance(sub.value, str)
            and id(sub) not in doc_ids
            and needle in sub.value
        ):
            return True
    return False


def _ast_references_ident(node: ast.AST, ident: str) -> bool:
    return any(
        (isinstance(sub, ast.Name) and sub.id == ident)
        or (isinstance(sub, ast.Attribute) and sub.attr == ident)
        for sub in ast.walk(node)
    )


def _ast_mapping_has_true_flag(node: ast.AST, key: str) -> bool:
    """Return True if AST node is a dict literal or dict(...) call assigning key=True."""
    if isinstance(node, ast.Dict):
        for k, v in zip(node.keys, node.values):
            if (
                isinstance(k, ast.Constant)
                and k.value == key
                and isinstance(v, ast.Constant)
                and v.value is True
            ):
                return True
    elif isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id == "dict":
        for kw in node.keywords:
            if kw.arg == key and isinstance(kw.value, ast.Constant) and kw.value.value is True:
                return True
    return False


def _ast_module_var_has_true_flag(tree: ast.Module, var_name: str, key: str) -> bool:
    for node in tree.body:
        if isinstance(node, ast.Assign):
            for target in node.targets:
                if isinstance(target, ast.Name) and target.id == var_name:
                    if _ast_mapping_has_true_flag(node.value, key):
                        return True
        elif isinstance(node, ast.AnnAssign) and isinstance(node.target, ast.Name) and node.target.id == var_name and node.value is not None:
            if _ast_mapping_has_true_flag(node.value, key):
                return True
    return False


def _ast_method_features_has_true_flag(tree: ast.Module, class_name: str, method_name: str, key: str) -> bool:
    for node in tree.body:
        if not (isinstance(node, ast.ClassDef) and node.name == class_name):
            continue
        for item in node.body:
            if not (isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef)) and item.name == method_name):
                continue
            for sub in ast.walk(item):
                if isinstance(sub, ast.Assign):
                    if any(isinstance(t, ast.Name) and t.id == "features" for t in sub.targets):
                        if _ast_mapping_has_true_flag(sub.value, key):
                            return True
                elif isinstance(sub, ast.Dict):
                    for k, v in zip(sub.keys, sub.values):
                        if isinstance(k, ast.Constant) and k.value == "features" and _ast_mapping_has_true_flag(v, key):
                            return True
    return False


def _find_core_memory_mcp_schema_violations(source: str) -> list[str]:
    """Verify `momo_update_core_memory` top-level and nested `operations.items` action enums."""
    expected = ["add", "patch", "remove"]
    mcp_ast = ast.parse(source, filename="mcp_bridge.py")
    core_mem_spec: dict[str, object] | None = None
    for node in ast.walk(mcp_ast):
        if isinstance(node, ast.Dict):
            kv = {k.value: v for k, v in zip(node.keys, node.values) if isinstance(k, ast.Constant)}
            if isinstance(kv.get("name"), ast.Constant) and kv["name"].value == "momo_update_core_memory":
                core_mem_spec = ast.literal_eval(node)
                break
    if not isinstance(core_mem_spec, dict):
        return ["mcp_bridge.py: missing momo_update_core_memory tool spec"]

    def _nested_get(obj: object, *keys: str) -> object:
        cur = obj
        for key in keys:
            if not isinstance(cur, dict):
                return None
            cur = cur.get(key)
        return cur

    violations: list[str] = []
    top_enum = _nested_get(core_mem_spec, "inputSchema", "properties", "action", "enum")
    if top_enum != expected:
        violations.append(
            f"mcp_bridge.py: momo_update_core_memory action.enum must be {expected!r}, got {top_enum!r}"
        )
    ops_enum = _nested_get(
        core_mem_spec, "inputSchema", "properties", "operations", "items", "properties", "action", "enum"
    )
    if ops_enum != expected:
        violations.append(
            f"mcp_bridge.py: momo_update_core_memory operations.items.properties.action.enum must be {expected!r}, got {ops_enum!r}"
        )
    return violations


def _strip_c_comments(source: str) -> str:
    """Replace // and /* ... */ comments with spaces while keeping strings and line numbers intact."""
    out: list[str] = []
    i = 0
    n = len(source)
    while i < n:
        ch = source[i]
        if ch == "/" and i + 1 < n and source[i + 1] == "/":
            out.append("  ")
            i += 2
            while i < n and source[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if ch == "/" and i + 1 < n and source[i + 1] == "*":
            depth = 1
            out.append("  ")
            i += 2
            while i < n and depth > 0:
                if source[i] == "/" and i + 1 < n and source[i + 1] == "*":
                    depth += 1
                    out.append("  ")
                    i += 2
                elif source[i] == "*" and i + 1 < n and source[i + 1] == "/":
                    depth -= 1
                    out.append("  ")
                    i += 2
                else:
                    out.append("\n" if source[i] == "\n" else " ")
                    i += 1
            continue
        if source.startswith('"""', i):
            out.append('"""')
            i += 3
            while i < n:
                if source[i] == "\\" and i + 1 < n:
                    out.append(source[i : i + 2])
                    i += 2
                    continue
                if source.startswith('"""', i):
                    out.append('"""')
                    i += 3
                    break
                out.append(source[i])
                i += 1
            continue
        if ch == '"':
            out.append('"')
            i += 1
            while i < n:
                if source[i] == "\\" and i + 1 < n:
                    out.append(source[i : i + 2])
                    i += 2
                    continue
                out.append(source[i])
                if source[i] == '"':
                    i += 1
                    break
                i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def _eval_int_ast(node: ast.AST) -> int | None:
    """Evaluate simple integer constant / arithmetic AST nodes (e.g. `8 * 1024 * 1024`)."""
    if isinstance(node, ast.Constant) and isinstance(node.value, int) and not isinstance(node.value, bool):
        return node.value
    if isinstance(node, ast.UnaryOp) and isinstance(node.op, ast.USub):
        val = _eval_int_ast(node.operand)
        return -val if val is not None else None
    if isinstance(node, ast.BinOp) and isinstance(node.op, (ast.Mult, ast.Add, ast.Sub)):
        left = _eval_int_ast(node.left)
        right = _eval_int_ast(node.right)
        if left is None or right is None:
            return None
        if isinstance(node.op, ast.Mult):
            return left * right
        if isinstance(node.op, ast.Add):
            return left + right
        return left - right
    return None


def _extract_str_literal_collection(node: ast.AST) -> set[str] | None:
    if isinstance(node, (ast.Set, ast.Tuple, ast.List)):
        items: set[str] = set()
        for elt in node.elts:
            if not (isinstance(elt, ast.Constant) and isinstance(elt.value, str)):
                return None
            items.add(elt.value.lower())
        return items
    if (
        isinstance(node, ast.Call)
        and isinstance(node.func, ast.Name)
        and node.func.id in {"set", "frozenset", "tuple", "list"}
        and len(node.args) == 1
    ):
        return _extract_str_literal_collection(node.args[0])
    return None


def _find_relay_host_parity_violations(
    relay_access_py: str,
    native_relay_swift: str,
    *,
    swift_client_relay: str | None = None,
    android_client_relay: str | None = None,
) -> list[str]:
    """Verify Swift NativeRelayHost and client RelayTransports (iOS + Android) enforce identical limits and required headers."""
    _ = relay_access_py
    violations: list[str] = []
    swift_clean = _strip_c_comments(native_relay_swift)

    def _extract_swift_str_set(ident: str) -> set[str] | None:
        m = re.search(rf"\bstatic\s+let\s+{re.escape(ident)}\b[^=]*=\s*\[([\s\S]*?)\]", swift_clean)
        if not m:
            return None
        return {s.lower() for s in re.findall(r'"([^"]+)"', m.group(1))}

    def _extract_swift_int(ident: str, src: str = swift_clean) -> int | None:
        m = re.search(rf"\b(?:public\s+|internal\s+|private\s+|fileprivate\s+)?static\s+let\s+{re.escape(ident)}\b[^=\n]*=\s*([^,\n]+)", src)
        if not m:
            return None
        expr_text = m.group(1).strip().replace("_", "")
        try:
            expr_ast = ast.parse(expr_text, mode="eval").body
        except SyntaxError:
            return None
        return _eval_int_ast(expr_ast)

    def _extract_kotlin_int(ident: str, src: str) -> int | None:
        m = re.search(rf"\b(?:const\s+)?val\s+{re.escape(ident)}\b[^=\n]*=\s*([^\n]+)", src)
        if not m:
            return None
        expr_text = re.sub(r"(\d)[lL]\b", r"\1", m.group(1).strip().replace("_", ""))
        try:
            expr_ast = ast.parse(expr_text, mode="eval").body
        except SyntaxError:
            return None
        return _eval_int_ast(expr_ast)

    sw_req_headers = _extract_swift_str_set("allowedRequestHeaders")
    sw_res_headers = _extract_swift_str_set("allowedResponseHeaders")
    if sw_req_headers is None:
        violations.append("NativeRelayHost.swift: missing `static let allowedRequestHeaders`")
    if sw_res_headers is None:
        violations.append("NativeRelayHost.swift: missing `static let allowedResponseHeaders`")

    host_limits: dict[str, int] = {}
    for sw_name in ("maxRequestBodyBytes", "maxAttachmentRequestBodyBytes", "maxRequestChunkBytes", "maxPendingUploadsPerRoom"):
        val = _extract_swift_int(sw_name)
        if val is None:
            violations.append(f"NativeRelayHost.swift: missing or unparseable `{sw_name}`")
        else:
            host_limits[sw_name] = val

    if swift_client_relay is not None:
        sw_client_clean = _strip_c_comments(swift_client_relay)
        for sw_name in ("maxRequestBodyBytes", "maxAttachmentRequestBodyBytes"):
            host_val = host_limits.get(sw_name)
            cl_val = _extract_swift_int(sw_name, sw_client_clean)
            if host_val is None or cl_val is None:
                violations.append(f"Relay client limit extraction failed for {sw_name}: host={host_val!r} vs RelayTransport.swift={cl_val!r}")
            elif host_val != cl_val:
                violations.append(f"Relay client limit drift: NativeRelayHost.swift {sw_name}={host_val} != RelayTransport.swift {sw_name}={cl_val}")
        if '"/momo/v1/conversation/attachments"' not in sw_client_clean:
            violations.append("RelayTransport.swift: missing /momo/v1/conversation/attachments exception for maxAttachmentRequestBodyBytes")

    if android_client_relay is not None:
        kt_client_clean = _strip_c_comments(android_client_relay)
        for kt_name, sw_name in (("MAX_REQUEST_BODY_BYTES", "maxRequestBodyBytes"), ("MAX_ATTACHMENT_REQUEST_BODY_BYTES", "maxAttachmentRequestBodyBytes")):
            host_val = host_limits.get(sw_name)
            kt_val = _extract_kotlin_int(kt_name, kt_client_clean)
            if host_val is None or kt_val is None:
                violations.append(f"Relay client limit extraction failed for {kt_name}: host={host_val!r} vs RelayTransport.kt={kt_val!r}")
            elif host_val != kt_val:
                violations.append(f"Relay client limit drift: NativeRelayHost.swift {sw_name}={host_val} != RelayTransport.kt {kt_name}={kt_val}")
        if '"/momo/v1/conversation/attachments"' not in kt_client_clean:
            violations.append("RelayTransport.kt: missing /momo/v1/conversation/attachments exception for MAX_ATTACHMENT_REQUEST_BODY_BYTES")

    return violations


def _find_life_pulse_engagement_exhaustiveness_violations(life_pulse_py: str) -> list[str]:
    """Verify every settled `engagement` tag emitted in `life_pulse.py` is aggregated in feedback summary."""
    try:
        tree = ast.parse(life_pulse_py, filename="life_pulse.py")
    except SyntaxError as exc:
        return [f"life_pulse.py: SyntaxError ({exc})"]

    funcs = {
        node.name: node
        for node in tree.body
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef))
    }
    producer = funcs.get("compute_proactive_engagement_records")
    aggregator = funcs.get("compute_proactive_engagement_feedback")
    if producer is None:
        return ["life_pulse.py: missing compute_proactive_engagement_records"]
    if aggregator is None:
        return ["life_pulse.py: missing compute_proactive_engagement_feedback"]

    def _collect_assigned_strs(expr: ast.AST) -> set[str]:
        if isinstance(expr, ast.Constant) and isinstance(expr.value, str):
            return {expr.value}
        if isinstance(expr, ast.IfExp):
            return _collect_assigned_strs(expr.body) | _collect_assigned_strs(expr.orelse)
        return set()

    emitted: set[str] = set()
    for node in ast.walk(producer):
        if isinstance(node, ast.Assign):
            if any(isinstance(t, ast.Name) and t.id == "engagement" for t in node.targets):
                emitted |= _collect_assigned_strs(node.value)
        elif isinstance(node, ast.AnnAssign) and isinstance(node.target, ast.Name) and node.target.id == "engagement":
            if node.value is not None:
                emitted |= _collect_assigned_strs(node.value)

    settled_tags = sorted(tag for tag in emitted if tag and tag != "pending")
    if not settled_tags:
        return ["life_pulse.py: no settled `engagement` tags found in compute_proactive_engagement_records"]

    doc_ids = _collect_docstring_ids(aggregator)
    handled_strs = {
        sub.value
        for sub in ast.walk(aggregator)
        if isinstance(sub, ast.Constant) and isinstance(sub.value, str) and id(sub) not in doc_ids
    }
    violations: list[str] = []
    for tag in settled_tags:
        if tag not in handled_strs:
            violations.append(
                f"life_pulse.py: settled engagement tag '{tag}' emitted by compute_proactive_engagement_records "
                "is not aggregated in compute_proactive_engagement_feedback"
            )
    return violations


_TIMESTAMP_CURSOR_IDENT_RE = re.compile(
    r"\b(?:after_ts|since_ts|before_ts|cursor_ts|watermark_ts|afterTs|sinceTs|beforeTs|cursorTs|watermarkTs)\b"
)
_TIMESTAMP_CURSOR_QUERY_KEY_RE = re.compile(
    r'"(?:after_ts|since_ts|before_ts|cursor_ts|watermark_ts)"'
)
_LOSSY_FLOAT_FORMAT_RE = re.compile(r'"%[^"\n]*\.[0-6][fF]"')
_STRING_FORMAT_CALL_RE = re.compile(r"\bString\s*(?:\(\s*format\s*:|\.format\s*\()")


def _find_lossy_float_timestamp_cursor_violations(source: str, rel_path: str) -> list[str]:
    """Catch lossy <=6-decimal float formatting on Unix-epoch timestamp pagination cursors (Swift & Kotlin)."""
    cleaned = _strip_c_comments(source)
    violations: list[str] = []
    n = len(cleaned)
    for match in _STRING_FORMAT_CALL_RE.finditer(cleaned):
        paren_idx = cleaned.find("(", match.start())
        if paren_idx == -1:
            continue
        depth = 0
        i = paren_idx
        end_idx = -1
        while i < n:
            ch = cleaned[i]
            if ch == '"':
                i += 1
                while i < n:
                    if cleaned[i] == "\\" and i + 1 < n:
                        i += 2
                        continue
                    if cleaned[i] == '"':
                        i += 1
                        break
                    i += 1
                continue
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0:
                    end_idx = i
                    break
            i += 1
        if end_idx == -1:
            continue
        call_args = cleaned[paren_idx : end_idx + 1]
        if not _LOSSY_FLOAT_FORMAT_RE.search(call_args):
            continue
        enclosing_prefix = ""
        back_depth = 0
        j = match.start() - 1
        stop_at = max(0, match.start() - 240)
        in_str = False
        while j >= stop_at:
            ch = cleaned[j]
            if ch == '"' and (j == 0 or cleaned[j - 1] != "\\"):
                in_str = not in_str
                j -= 1
                continue
            if not in_str:
                if ch == ")":
                    back_depth += 1
                elif ch == "(":
                    if back_depth == 0:
                        enclosing_prefix = cleaned[j + 1 : match.start()]
                        break
                    back_depth -= 1
                elif back_depth == 0 and ch in ";{}":
                    break
            j -= 1
        if _TIMESTAMP_CURSOR_IDENT_RE.search(call_args) or _TIMESTAMP_CURSOR_QUERY_KEY_RE.search(enclosing_prefix):
            line_no = cleaned.count("\n", 0, match.start()) + 1
            violations.append(
                f"{rel_path}:{line_no}: lossy fixed-decimal float format (<= 6 decimals) on timestamp delta cursor; "
                "preserve full IEEE-754 precision (e.g. %.9f / unrounded decimal) or use integer microseconds/seq"
            )
    return violations


_RETIRED_HERMES_IMPORT_ROOTS = frozenset({
    "hermes_cli",
    "hermes_constants",
    "hermes_state",
    "hermes_state_runtime",
    "agent",
    "gateway",
    "tools",
    "pm",
})
_RETIRED_HERMES_SKIP_DIRS = frozenset({".venv", "node_modules", ".build", ".gradle", "__pycache__", ".git"})


def _find_retired_hermes_import_violations(root: Path) -> list[str]:
    """Ensure zero Python modules in Apps/Scripts/Services/Tests import retired Vendor/HermesAgent packages."""
    violations: list[str] = []
    for scan_root in ("Apps", "Scripts", "Services", "Tests"):
        base = root / scan_root
        if not base.is_dir():
            continue
        for py_file in sorted(base.rglob("*.py")):
            rel_path = py_file.relative_to(root)
            if any(part in _RETIRED_HERMES_SKIP_DIRS for part in rel_path.parts):
                continue
            rel = rel_path.as_posix()
            try:
                tree = ast.parse(py_file.read_text(encoding="utf-8"), filename=rel)
            except (OSError, SyntaxError) as exc:
                violations.append(f"{rel}: failed to parse ({exc})")
                continue
            for node in ast.walk(tree):
                if isinstance(node, ast.Import):
                    for alias in node.names:
                        top = alias.name.split(".", 1)[0]
                        if top in _RETIRED_HERMES_IMPORT_ROOTS:
                            violations.append(f"{rel}:{node.lineno} imports {alias.name}")
                elif isinstance(node, ast.ImportFrom) and node.level == 0 and node.module:
                    top = node.module.split(".", 1)[0]
                    if top in _RETIRED_HERMES_IMPORT_ROOTS:
                        violations.append(f"{rel}:{node.lineno} imports from {node.module}")
    return violations


def _find_agent_runtime_test_runner_violations(root: Path) -> list[str]:
    """Ensure AgentRuntime tests stay auto-discovered in CI with justified, live opt-outs."""
    violations: list[str] = []
    runner_rel = "Tests/Support/run-agent-runtime-tests.py"
    ci_rel = ".github/workflows/ci.yml"
    runner_path = root / runner_rel
    ci_path = root / ci_rel
    if not runner_path.is_file():
        return [f"{runner_rel}: missing AgentRuntime test runner"]
    if not ci_path.is_file():
        return [f"{ci_rel}: missing CI workflow"]

    runner_src = runner_path.read_text(encoding="utf-8", errors="ignore")
    ci_yml = ci_path.read_text(encoding="utf-8", errors="ignore")
    if runner_rel not in ci_yml:
        violations.append(f"{ci_rel}: must invoke {runner_rel}")
    if "pnpm --dir Vendor/SuperAgent test" not in ci_yml:
        violations.append(f"{ci_rel}: must run pnpm --dir Vendor/SuperAgent test")
    has_node_cjs_glob = False
    for _lineno, _shell, block_lines in _iter_workflow_run_blocks(ci_yml):
        active = "\n".join(re.sub(r"(?:^|\s)#.*$", "", line) for line in block_lines)
        if "Tests/Support/*.test.cjs" in active and re.search(r"\bnode\b", active):
            has_node_cjs_glob = True
            break
    if not has_node_cjs_glob:
        violations.append(
            f"{ci_rel}: must auto-discover and run Tests/Support/*.test.cjs via `node` rather than hardcoding individual .test.cjs files"
        )

    try:
        tree = ast.parse(runner_src, filename=runner_rel)
    except SyntaxError as exc:
        return [f"{runner_rel}: syntax error ({exc})"]

    discover_fn: ast.FunctionDef | None = None
    assignments: dict[str, ast.AST | None] = {}
    for stmt in tree.body:
        if isinstance(stmt, ast.FunctionDef) and stmt.name == "discover_core_test_files":
            discover_fn = stmt
        elif isinstance(stmt, ast.AnnAssign) and isinstance(stmt.target, ast.Name):
            assignments[stmt.target.id] = stmt.value
        elif isinstance(stmt, ast.Assign):
            for target in stmt.targets:
                if isinstance(target, ast.Name):
                    assignments[target.id] = stmt.value

    core_dirs_node = assignments.get("CORE_TEST_DIRS")
    core_assign_node = assignments.get("CORE_TEST_FILES")
    non_ci_node = assignments.get("NON_CI_TEST_FILES")
    required_mods_node = assignments.get("REQUIRED_TEST_MODULES")

    core_test_dirs: set[str] = set()
    if not isinstance(core_dirs_node, (ast.Tuple, ast.List)) or not core_dirs_node.elts:
        violations.append(
            f"{runner_rel}: CORE_TEST_DIRS must be a non-empty tuple/list of repo-relative test directories under Tests/"
        )
    else:
        for elt in core_dirs_node.elts:
            if not isinstance(elt, ast.Constant) or not isinstance(elt.value, str) or not elt.value.strip():
                violations.append(f"{runner_rel}: CORE_TEST_DIRS entries must be non-empty string paths")
                continue
            raw_dir = elt.value
            canonical_dir = Path(raw_dir).as_posix()
            if raw_dir != canonical_dir or not canonical_dir.startswith("Tests/") or ".." in Path(canonical_dir).parts:
                violations.append(f"{runner_rel}: CORE_TEST_DIRS entry '{raw_dir}' must be a canonical relative path under Tests/")
            elif canonical_dir in core_test_dirs:
                violations.append(f"{runner_rel}: duplicate CORE_TEST_DIRS entry '{canonical_dir}'")
            elif not (root / canonical_dir).is_dir():
                violations.append(f"{runner_rel}: stale CORE_TEST_DIRS entry '{canonical_dir}' does not exist on disk")
            core_test_dirs.add(canonical_dir)

    def _has_test_glob(node: ast.AST) -> bool:
        return any(
            isinstance(child, ast.Call)
            and isinstance(child.func, ast.Attribute)
            and child.func.attr == "glob"
            and child.args
            and isinstance(child.args[0], ast.Constant)
            and child.args[0].value == "test_*.py"
            for child in ast.walk(node)
        )

    iterates_core_dirs_with_glob = False
    if discover_fn is not None:
        for node in ast.walk(discover_fn):
            if (
                isinstance(node, ast.For)
                and isinstance(node.iter, ast.Name)
                and node.iter.id == "CORE_TEST_DIRS"
                and _has_test_glob(node)
            ):
                iterates_core_dirs_with_glob = True
                break
            if isinstance(node, (ast.GeneratorExp, ast.ListComp, ast.SetComp)):
                if (
                    any(
                        isinstance(gen.iter, ast.Name) and gen.iter.id == "CORE_TEST_DIRS"
                        for gen in node.generators
                    )
                    and _has_test_glob(node)
                ):
                    iterates_core_dirs_with_glob = True
                    break
    if not iterates_core_dirs_with_glob:
        violations.append(
            f"{runner_rel}: discover_core_test_files() must iterate CORE_TEST_DIRS directly and auto-discover via .glob('test_*.py')"
        )
    if not (
        isinstance(core_assign_node, ast.Call)
        and isinstance(core_assign_node.func, ast.Name)
        and core_assign_node.func.id == "discover_core_test_files"
    ):
        violations.append(
            f"{runner_rel}: CORE_TEST_FILES must call discover_core_test_files(), not a manual hardcoded list"
        )

    excluded_keys: set[str] = set()
    if not isinstance(non_ci_node, ast.Dict):
        violations.append(f"{runner_rel}: NON_CI_TEST_FILES must be a dict mapping repo-relative test path -> justification")
    else:
        for key_node, val_node in zip(non_ci_node.keys, non_ci_node.values):
            if not isinstance(key_node, ast.Constant) or not isinstance(key_node.value, str):
                violations.append(f"{runner_rel}: NON_CI_TEST_FILES keys must be string paths")
                continue
            raw_rel = key_node.value
            rel_path = Path(raw_rel)
            canonical_rel = rel_path.as_posix()
            excluded_keys.add(canonical_rel)
            if (
                raw_rel != canonical_rel
                or not canonical_rel.startswith("Tests/")
                or ".." in rel_path.parts
                or not rel_path.name.startswith("test_")
                or not canonical_rel.endswith(".py")
            ):
                violations.append(f"{runner_rel}: NON_CI_TEST_FILES entry '{raw_rel}' must be a canonical path matching Tests/**/test_*.py")
            elif not (root / canonical_rel).is_file():
                violations.append(f"{runner_rel}: stale NON_CI_TEST_FILES entry '{canonical_rel}' does not exist on disk")
            if not isinstance(val_node, ast.Constant) or not isinstance(val_node.value, str) or not val_node.value.strip():
                violations.append(f"{runner_rel}: NON_CI_TEST_FILES entry '{raw_rel}' must include a non-empty justification")

    for required_suite in (
        "Tests/AgentRuntime/test_superagent_runtime.py",
        "Tests/AgentRuntime/test_architecture_invariants.py",
        "Tests/AgentRuntime/test_situational_context.py",
        "Tests/AgentRuntime/test_runtime.py",
        "Tests/Python/test_mac_audio_transfer_robustness.py",
    ):
        if required_suite in excluded_keys:
            violations.append(f"{runner_rel}: critical suite '{required_suite}' must not be excluded in NON_CI_TEST_FILES")

    tests_root = root / "Tests"
    if tests_root.is_dir():
        for py_test in sorted(tests_root.rglob("test_*.py")):
            if not py_test.is_file():
                continue
            rel_path = py_test.relative_to(root)
            if any(part.startswith(".") or part in ("__pycache__", "node_modules") for part in rel_path.parts):
                continue
            rel = rel_path.as_posix()
            parent_rel = py_test.parent.relative_to(root).as_posix()
            if parent_rel not in core_test_dirs and rel not in excluded_keys:
                violations.append(
                    f"{runner_rel}: uncovered Python test suite '{rel}' is outside CORE_TEST_DIRS ({sorted(core_test_dirs)}) and not justified in NON_CI_TEST_FILES"
                )

    if isinstance(required_mods_node, (ast.Tuple, ast.List)):
        required_mods = [
            elt.value for elt in required_mods_node.elts
            if isinstance(elt, ast.Constant) and isinstance(elt.value, str)
        ]
        pip_pkgs: set[str] = set()
        for line in ci_yml.splitlines():
            if "pip install" in line:
                after = line.split("pip install", 1)[1]
                for token in after.split():
                    if token.startswith("-"):
                        continue
                    base = re.split(r"[<>=!~\[]", token, maxsplit=1)[0].strip().lower()
                    if base:
                        pip_pkgs.add(base)
        for mod in required_mods:
            if mod.lower() not in pip_pkgs:
                violations.append(
                    f"{ci_rel}: pip install step is missing required AgentRuntime test module '{mod}' declared in {runner_rel}"
                )

    return violations


def _strip_c_style_comments(source: str) -> str:
    """Replace // and /* ... */ (nested) comments with spaces while keeping string literals intact."""
    out: list[str] = []
    i = 0
    n = len(source)
    while i < n:
        ch = source[i]
        if ch == "/" and i + 1 < n and source[i + 1] == "/":
            out.append("  ")
            i += 2
            while i < n and source[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if ch == "/" and i + 1 < n and source[i + 1] == "*":
            depth = 1
            out.append("  ")
            i += 2
            while i < n and depth > 0:
                if source[i] == "/" and i + 1 < n and source[i + 1] == "*":
                    depth += 1
                    out.append("  ")
                    i += 2
                elif source[i] == "*" and i + 1 < n and source[i + 1] == "/":
                    depth -= 1
                    out.append("  ")
                    i += 2
                else:
                    out.append("\n" if source[i] == "\n" else " ")
                    i += 1
            continue
        if source.startswith('"""', i):
            out.append('"""')
            i += 3
            while i < n:
                if source[i] == "\\" and i + 1 < n:
                    out.append(source[i : i + 2])
                    i += 2
                    continue
                if source.startswith('"""', i):
                    out.append('"""')
                    i += 3
                    break
                out.append(source[i])
                i += 1
            continue
        if ch == '"':
            out.append('"')
            i += 1
            while i < n:
                if source[i] == "\\" and i + 1 < n:
                    out.append(source[i : i + 2])
                    i += 2
                    continue
                out.append(source[i])
                i += 1
                if source[i - 1] == '"':
                    break
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def _extract_balanced_parens(source: str, open_paren_idx: int) -> tuple[str, int] | None:
    """Return `(paren_text, close_paren_idx)` starting at `(`, skipping quoted string/char literals."""
    if open_paren_idx < 0 or open_paren_idx >= len(source) or source[open_paren_idx] != "(":
        return None
    depth = 0
    i = open_paren_idx
    n = len(source)
    while i < n:
        ch = source[i]
        if ch in "\"'":
            nxt = _skip_c_string_or_char(source, i)
            if nxt != i:
                i = nxt
                continue
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return source[open_paren_idx : i + 1], i
        i += 1
    return None


def _split_top_level_or_clauses(expr: str, op: str = "||") -> list[str]:
    """Split a Swift/Kotlin boolean expression on top-level `op` (`||` or `&&`) outside nested parens/braces/brackets/strings."""
    clauses: list[str] = []
    start = 0
    paren = 0
    brace = 0
    bracket = 0
    i = 0
    n = len(expr)
    while i < n:
        ch = expr[i]
        if ch in "\"'":
            nxt = _skip_c_string_or_char(expr, i)
            if nxt != i:
                i = nxt
                continue
        if ch == "(":
            paren += 1
        elif ch == ")":
            paren = max(0, paren - 1)
        elif ch == "{":
            brace += 1
        elif ch == "}":
            brace = max(0, brace - 1)
        elif ch == "[":
            bracket += 1
        elif ch == "]":
            bracket = max(0, bracket - 1)
        elif paren == 0 and brace == 0 and bracket == 0 and expr.startswith(op, i):
            clauses.append(expr[start:i])
            i += len(op)
            start = i
            continue
        i += 1
    clauses.append(expr[start:])
    return [c.strip() for c in clauses if c.strip()]


def _flatten_top_level_and_clauses(expr: str) -> list[str]:
    """Recursively unwrap balanced outer parens and split on top-level `&&`."""
    s = expr.strip()
    while s.startswith("(") and s.endswith(")"):
        ex = _extract_balanced_parens(s, 0)
        if ex and ex[1] == len(s) - 1:
            s = s[1:-1].strip()
        else:
            break
    parts = _split_top_level_or_clauses(s, op="&&")
    if len(parts) == 1:
        return parts
    out: list[str] = []
    for part in parts:
        out.extend(_flatten_top_level_and_clauses(part))
    return out


def _extract_swift_top_level_returns(block: str) -> list[str]:
    """Extract expressions returned at brace-depth 0 inside a `{ ... }` Swift block."""
    if not (block.startswith("{") and block.endswith("}")):
        return []
    inner = block[1:-1]
    returns: list[str] = []
    brace = 0
    paren = 0
    i = 0
    n = len(inner)
    while i < n:
        ch = inner[i]
        if ch == "{":
            brace += 1
            i += 1
            continue
        if ch == "}":
            brace = max(0, brace - 1)
            i += 1
            continue
        if ch == "(":
            paren += 1
            i += 1
            continue
        if ch == ")":
            paren = max(0, paren - 1)
            i += 1
            continue
        if (
            brace == 0
            and paren == 0
            and inner.startswith("return", i)
            and (i == 0 or not (inner[i - 1].isalnum() or inner[i - 1] == "_"))
            and (i + 6 >= n or not (inner[i + 6].isalnum() or inner[i + 6] == "_"))
        ):
            expr_start = i + 6
            j = expr_start
            eb = 0
            ep = 0
            while j < n:
                c = inner[j]
                if c == "{":
                    eb += 1
                elif c == "}":
                    if eb == 0:
                        break
                    eb -= 1
                elif c == "(":
                    ep += 1
                elif c == ")":
                    ep = max(0, ep - 1)
                elif eb == 0 and ep == 0 and c == ";":
                    break
                j += 1
            expr = inner[expr_start:j].strip()
            if expr:
                returns.append(expr)
            i = j + 1
            continue
        i += 1
    return returns


_PHONE_BG_FOREGROUND_GATE_RE = re.compile(
    r"\bconnectionManager\s*\.\s*(?:state\s*==\s*\.ready|permitsForegroundTransfers|permitsTransfers)\b"
)
_PHONE_BG_OVERRIDE_RE = re.compile(r"\b(?:permitsBackgroundDelivery|contextDelivery\s*\.\s*isActive)\b")


def _find_phone_background_delivery_violations(source: str) -> list[str]:
    """Verify PhoneRemoteAgent background delivery never gates on foreground-only `.ready`
    and keeps `leavingForeground()`'s `wasOffline` pending check aligned with `contextDelivery.needsDelivery`.
    """
    violations: list[str] = []
    cleaned = _strip_swift_comments_and_strings(source)

    cd_match = re.search(r"\bPhoneContextDelivery\s*\(", cleaned)
    if not cd_match:
        return ["PhoneRemoteAgent.swift: missing PhoneContextDelivery(...) initialization"]
    cd_extracted = _extract_balanced_parens(cleaned, cd_match.end() - 1)
    if not cd_extracted:
        return ["PhoneRemoteAgent.swift: unbalanced PhoneContextDelivery(...) arguments"]
    cd_args, _ = cd_extracted

    needs_match = re.search(r"\bneedsDelivery\s*:\s*\{", cd_args)
    deliver_match = re.search(r"\bdeliver\s*:\s*\{", cd_args)
    if not needs_match or not deliver_match:
        return ["PhoneRemoteAgent.swift: PhoneContextDelivery must define needsDelivery and deliver closures"]
    needs_extracted = _extract_brace_block(cd_args, needs_match.end() - 1)
    deliver_extracted = _extract_brace_block(cd_args, deliver_match.end() - 1)
    if not needs_extracted or not deliver_extracted:
        return ["PhoneRemoteAgent.swift: failed to parse needsDelivery/deliver closures"]
    needs_body, _ = needs_extracted
    deliver_body, _ = deliver_extracted

    # 1. Background `deliver` (and transitive PhoneRemoteAgent helpers it invokes) must not gate on
    #    foreground-only `connectionManager.state == .ready` / `permitsForegroundTransfers` / `permitsTransfers`.
    if _PHONE_BG_FOREGROUND_GATE_RE.search(deliver_body) and not _PHONE_BG_OVERRIDE_RE.search(deliver_body):
        violations.append(
            "PhoneRemoteAgent.swift: contextDelivery.deliver gates on foreground-only connectionManager readiness "
            "(leavingForeground() resets state to .idle; use permitsBackgroundDelivery)"
        )

    funcs_by_name: dict[str, list[tuple[str, str]]] = {}
    for name, params, body in _extract_swift_functions(source):
        funcs_by_name.setdefault(name, []).append((params, body))

    call_re = re.compile(r"(?<![\w.])(?:self\s*\??\.\s*)?([A-Za-z_][A-Za-z0-9_]*)\s*\(")
    worklist: list[tuple[str, str]] = [("contextDelivery.deliver", deliver_body)]
    visited: set[tuple[str, bool]] = set()
    reported_helpers: set[str] = set()

    while worklist:
        caller_label, block = worklist.pop()
        for cm in call_re.finditer(block):
            fn_name = cm.group(1)
            if fn_name not in funcs_by_name:
                continue
            args_ext = _extract_balanced_parens(block, cm.end() - 1)
            call_args = args_ext[0] if args_ext else "()"
            empty_args = call_args.strip() == "()"
            visit_key = (fn_name, empty_args)
            if visit_key in visited:
                continue
            visited.add(visit_key)
            for params, fn_body in funcs_by_name[fn_name]:
                if _PHONE_BG_FOREGROUND_GATE_RE.search(fn_body):
                    has_bg_override = bool(_PHONE_BG_OVERRIDE_RE.search(fn_body))
                    has_context_active = bool(re.search(r"\bcontextDelivery\s*\.\s*isActive\b", fn_body))
                    default_false_bools = re.findall(
                        r"([A-Za-z_][A-Za-z0-9_]*)\s*:\s*Bool\s*=\s*false\b", params
                    )
                    if not has_bg_override:
                        if fn_name not in reported_helpers:
                            reported_helpers.add(fn_name)
                            violations.append(
                                f"PhoneRemoteAgent.swift: {caller_label} calls {fn_name}(...) which gates on "
                                "foreground-only connectionManager readiness without permitsBackgroundDelivery / "
                                "contextDelivery.isActive (dead code in background)"
                            )
                    elif default_false_bools and not has_context_active:
                        explicitly_false = any(
                            re.search(rf"\b{re.escape(p)}\s*:\s*false\b", call_args)
                            for p in default_false_bools
                        )
                        explicitly_true = any(
                            re.search(rf"\b{re.escape(p)}\s*:\s*true\b", call_args)
                            for p in default_false_bools
                        )
                        if empty_args or explicitly_false:
                            if fn_name not in reported_helpers:
                                reported_helpers.add(fn_name)
                                violations.append(
                                    f"PhoneRemoteAgent.swift: {caller_label} invokes {fn_name}{call_args} with "
                                    "foreground-only default arguments instead of enabling background delivery"
                                )
                        elif explicitly_true:
                            if fn_name not in reported_helpers:
                                reported_helpers.add(fn_name)
                                violations.append(
                                    f"PhoneRemoteAgent.swift: {caller_label} passes hardcoded `true` to "
                                    f"{fn_name}{call_args}; pass dynamic background state (e.g. `!self.active`) "
                                    "for readiness gating because contextDelivery.request() also executes in foreground"
                                )
                worklist.append((fn_name, fn_body))

    # 2. `leavingForeground()`'s `if wasOffline` pending check must cover every pending clause in `needsDelivery`.
    leaving_entries = funcs_by_name.get("leavingForeground", [])
    if not leaving_entries:
        violations.append("PhoneRemoteAgent.swift: missing leavingForeground() method")
        return violations
    leaving_body = leaving_entries[0][1]
    offline_match = re.search(r"\bif\s+wasOffline\b[^{]*\{", leaving_body)
    if not offline_match:
        violations.append("PhoneRemoteAgent.swift: leavingForeground() missing `if wasOffline { ... }` block")
        return violations
    offline_extracted = _extract_brace_block(leaving_body, offline_match.end() - 1)
    if not offline_extracted:
        violations.append("PhoneRemoteAgent.swift: failed to parse `if wasOffline` block in leavingForeground()")
        return violations
    offline_body, _ = offline_extracted

    def _norm(expr: str) -> str:
        s = re.sub(r"\bself\s*\??\.", "", expr)
        return re.sub(r"\s+", " ", s).strip()

    norm_offline = _norm(offline_body)
    if not re.search(r"\bcontextDelivery\s*\.\s*needsDelivery\b", norm_offline):
        ret_exprs = [e for e in _extract_swift_top_level_returns(needs_body) if e not in ("false", "true")]
        if not ret_exprs:
            violations.append("PhoneRemoteAgent.swift: could not parse return expression in contextDelivery.needsDelivery")
        else:
            for clause in _split_top_level_or_clauses(ret_exprs[-1]):
                norm_clause = _norm(clause)
                if norm_clause and norm_clause not in norm_offline:
                    violations.append(
                        f"PhoneRemoteAgent.swift: leavingForeground() `if wasOffline` pending check omits "
                        f"`{norm_clause}` from contextDelivery.needsDelivery (offline queue would never schedule BGTask)"
                    )

    # 3. Warm `leavingForeground()` vs cold BGTask wake boundary: `contextDelivery.deliver` also runs
    #    during foreground and warm grace-period transitions where `active == false` while `store.isObserving`
    #    still keeps live uploads and SSE open. Destructive transport resets (`breakDERP:` != `false` or
    #    `relayTransport?.resetConnection()`) must be gated by a cold-wake predicate checking `isObserving`.
    cold_wake_vars: set[str] = set()
    for decl in re.finditer(r"\b(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*([^\n;]+)", deliver_body):
        if re.search(r"\bisObserving\b", decl.group(2)):
            cold_wake_vars.add(decl.group(1))
    cold_wake_tokens = [r"\bisObserving\b"] + [rf"\b{re.escape(v)}\b" for v in sorted(cold_wake_vars)]
    cold_wake_re = re.compile("|".join(cold_wake_tokens))

    def _position_gated_by_cold_wake(block: str, pos: int) -> bool:
        prefix = block[:pos]
        # Preceding `guard ... else { ... return/throw ... }` containing a cold-wake token.
        for gm in re.finditer(r"\bguard\b", prefix):
            else_m = re.search(r"\belse\s*\{", prefix[gm.end() :])
            if not else_m:
                continue
            cond = prefix[gm.end() : gm.end() + else_m.start()]
            if not cold_wake_re.search(cond):
                continue
            body_ext = _extract_brace_block(prefix, gm.end() + else_m.end() - 1)
            if body_ext and re.search(r"\b(?:return|throw)\b", body_ext[0]):
                return True
        # Enclosing `if ... { ... }` whose header checks a cold-wake token.
        for im in re.finditer(r"\bif\b", prefix):
            brace_idx = prefix.find("{", im.end())
            if brace_idx == -1:
                continue
            cond = prefix[im.end() : brace_idx]
            if not cold_wake_re.search(cond):
                continue
            ext = _extract_brace_block(block, brace_idx)
            if ext and brace_idx < pos < ext[1]:
                return True
        return False

    for bm in re.finditer(r"\bbreakDERP\s*:", deliver_body):
        arg_expr = _extract_swift_arg_expr(deliver_body, bm.end()).strip()
        norm_arg = re.sub(r"\s+", " ", arg_expr)
        if norm_arg == "false":
            continue
        if norm_arg == "true":
            if not _position_gated_by_cold_wake(deliver_body, bm.start()):
                violations.append(
                    "PhoneRemoteAgent.swift: contextDelivery.deliver passes unguarded `breakDERP: true`; "
                    "leavingForeground() invokes contextDelivery.request() while active uploads/SSE are still live — "
                    "gate destructive transport resets on cold-wake state checking `store?.isObserving != true`"
                )
        elif re.fullmatch(r"!\s*(?:self\s*\??\.)?active", norm_arg):
            violations.append(
                "PhoneRemoteAgent.swift: contextDelivery.deliver passes bare `breakDERP: !self.active`; "
                "leavingForeground() flips `active = false` synchronously while `store.isObserving` is still live — "
                "gate destructive transport resets on cold-wake state checking `store?.isObserving != true`"
            )
        elif not cold_wake_re.search(norm_arg) and not _position_gated_by_cold_wake(deliver_body, bm.start()):
            violations.append(
                f"PhoneRemoteAgent.swift: contextDelivery.deliver arms `breakDERP: {norm_arg}` without gating on "
                "`isObserving` (warm leavingForeground() keeps active uploads/SSE alive while `active == false`)"
            )

    for rm in re.finditer(r"\brelayTransport\s*\??\.\s*resetConnection\s*\(", deliver_body):
        if not _position_gated_by_cold_wake(deliver_body, rm.start()):
            violations.append(
                "PhoneRemoteAgent.swift: contextDelivery.deliver invokes `relayTransport?.resetConnection()` "
                "without gating on cold-wake state checking `store?.isObserving != true` "
                "(leavingForeground() sets `needsRelayForegroundReset = true` while live uploads/SSE are still running)"
            )

    return violations


def _extract_swift_arg_expr(source: str, start: int) -> str:
    """Extract a Swift call argument expression from `start` up to the next top-level `,` or `)`."""
    depth_paren = 0
    depth_bracket = 0
    depth_brace = 0
    i = start
    n = len(source)
    while i < n:
        ch = source[i]
        if ch == "(":
            depth_paren += 1
        elif ch == ")":
            if depth_paren == 0 and depth_bracket == 0 and depth_brace == 0:
                break
            depth_paren = max(0, depth_paren - 1)
        elif ch == "[":
            depth_bracket += 1
        elif ch == "]":
            depth_bracket = max(0, depth_bracket - 1)
        elif ch == "{":
            depth_brace += 1
        elif ch == "}":
            depth_brace = max(0, depth_brace - 1)
        elif ch == "," and depth_paren == 0 and depth_bracket == 0 and depth_brace == 0:
            break
        i += 1
    return source[start:i]


def _find_phone_header_viewport_violations(source: str) -> list[str]:
    """Verify `PhoneHeaderViewport` tracks `minY` via `onGeometryChange` (no `GeometryReader`),
    measures `drawingMinY` before `.ignoresSafeArea(.container, edges: .top)`, and never silently
    suppresses a real measured `0` inset back to a hardcoded non-zero fallback.
    """
    cleaned = _strip_swift_comments_and_strings(source)
    struct_match = re.search(r"\bstruct\s+PhoneHeaderViewport\b[^{]*\{", cleaned)
    if not struct_match:
        return ["ClientPageSurface.swift: missing `struct PhoneHeaderViewport`"]
    extracted = _extract_brace_block(cleaned, struct_match.end() - 1)
    if not extracted:
        return ["ClientPageSurface.swift: unbalanced `struct PhoneHeaderViewport` body"]
    viewport_src, _ = extracted

    violations: list[str] = []
    if re.search(r"\bGeometryReader\b", viewport_src):
        violations.append(
            "ClientPageSurface.swift: PhoneHeaderViewport must not use GeometryReader height rebuilds during keyboard animation"
        )
    if "onGeometryChange(for: CGFloat.self)" not in viewport_src or "visibleMinY" not in viewport_src:
        violations.append(
            "ClientPageSurface.swift: PhoneHeaderViewport must track minY via onGeometryChange(for: CGFloat.self) and visibleMinY"
        )

    drawing_idx = viewport_src.find("drawingMinY = value")
    ignores_idx = viewport_src.find(".ignoresSafeArea(.container, edges: .top)")
    if drawing_idx == -1 or ignores_idx == -1 or drawing_idx >= ignores_idx:
        violations.append(
            "ClientPageSurface.swift: PhoneHeaderViewport must place drawingMinY onGeometryChange BEFORE "
            ".ignoresSafeArea(.container, edges: .top) so headerInset does not collapse to 0"
        )

    # Reject silent zero-inset suppression (e.g. `measuredInset.flatMap { $0 > 0.5 ? $0 : nil }` or
    # `measuredInset > 0.5 ? measuredInset : Self.initialInset`): once both geometry callbacks fire,
    # a measured 0 must propagate rather than silently masking regressions or locking zero-overlap layouts.
    silent_zero_patterns = (
        re.compile(r"\.flatMap\s*\{[^}]*[<>]=?\s*[0-9.]+[^}]*\bnil\b"),
        re.compile(r"\b(?:measuredInset|inset|headerInset)\b(?:\s*\?\?\s*[0-9.]+\s*\))?\s*(?:>|>=|<=|<)\s*[0-9.]+\s*\?"),
        re.compile(r"\bguard\s+(?:let\s+)?(?:measuredInset|inset|headerInset)\b[^;{]*[<>]=?\s*[0-9.]+[^;{]*\belse\s*\{\s*return\s+nil\b"),
        re.compile(r"\bif\s+(?:measuredInset|inset|headerInset)\s*<=?\s*[0-9.]+\s*\{\s*return\s+nil\b"),
    )
    if any(pat.search(viewport_src) for pat in silent_zero_patterns):
        violations.append(
            "ClientPageSurface.swift: PhoneHeaderViewport must not silently suppress measured `<= 0.5` / `0` insets "
            "back to a hardcoded non-zero fallback (masks `drawingMinY == visibleMinY` regressions and traps genuine "
            "zero-overlap layouts; fall back only while `measuredInset == nil`)"
        )

    return violations


def _find_attachment_count_limit_parity_violations(root: Path) -> list[str]:
    """Verify per-message attachment count limit stays aligned across Mac Python gateway,
    Swift AgentAttachment, Kotlin AgentAttachment, and Apple/Android composer UI call sites.
    """
    violations: list[str] = []
    targets = (
        ("Apps/MacApp/Runtime/superagent_gateway.py", r"\bMAX_MESSAGE_ATTACHMENT_COUNT\s*=\s*(\d+)\b", "Python MAX_MESSAGE_ATTACHMENT_COUNT"),
        ("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/AgentAttachment.swift", r"\bpublic\s+static\s+let\s+maxAttachmentCount\s*=\s*(\d+)\b", "Swift AgentAttachment.maxAttachmentCount"),
        ("Apps/AndroidApp/app/src/main/java/com/momoagent/android/data/AgentModels.kt", r"\bconst\s+val\s+MAX_ATTACHMENT_COUNT\s*:\s*Int\s*=\s*(\d+)\b", "Kotlin AgentAttachment.MAX_ATTACHMENT_COUNT"),
    )
    limits: dict[str, int] = {}
    for rel_path, pattern, label in targets:
        path = root / rel_path
        if not path.is_file():
            violations.append(f"{rel_path}: missing file for {label}")
            continue
        text = path.read_text(encoding="utf-8")
        m = re.search(pattern, text)
        if not m:
            violations.append(f"{rel_path}: missing {label} constant definition")
            continue
        limits[label] = int(m.group(1))
    if len(limits) == len(targets):
        unique_values = set(limits.values())
        if len(unique_values) != 1 or next(iter(unique_values)) < 9:
            summary = ", ".join(f"{k}={v}" for k, v in limits.items())
            violations.append(f"Per-message attachment count limit drift or regression (< 9): {summary}")

    gw_path = root / "Apps/MacApp/Runtime/superagent_gateway.py"
    if gw_path.is_file():
        gw_text = gw_path.read_text(encoding="utf-8")
        validate_fn = _extract_python_function(gw_text, "_validate_attachments")
        if validate_fn is None or "MAX_MESSAGE_ATTACHMENT_COUNT" not in validate_fn:
            violations.append(
                "Apps/MacApp/Runtime/superagent_gateway.py: _validate_attachments must enforce MAX_MESSAGE_ATTACHMENT_COUNT"
            )

    stray_four_guard_re = re.compile(
        r"(?:\battachments(?:Count)?\s*\.\s*(?:count|size)\s*(?:>=|<=|<|>)\s*4\b"
        r"|\battachmentsCount\s*<\s*4\b"
        r"|\b4\s*-\s*attachments(?:Count|\s*\.\s*count)\b"
        r"|\bdraftAttachments\s*\.\s*count\s*\?\?\s*0\)\s*<=\s*4\b"
        r"|\bothers\s*\.\s*size\s*>=\s*4\b)"
    )
    ui_checks = (
        ("Apps/ClientUI/ClientControls.swift", "AgentAttachment.maxAttachmentCount"),
        ("Apps/ClientUI/ComposerSurface.swift", "AgentAttachment.maxAttachmentCount"),
        ("Apps/AndroidApp/app/src/main/java/com/momoagent/android/remote/ConversationStore.kt", "AgentAttachment.MAX_ATTACHMENT_COUNT"),
        ("Apps/AndroidApp/app/src/main/java/com/momoagent/android/ui/ChatScreen.kt", "AgentAttachment.MAX_ATTACHMENT_COUNT"),
    )
    for rel_path, token in ui_checks:
        path = root / rel_path
        if not path.is_file():
            violations.append(f"{rel_path}: missing required attachment-limit UI/store file")
            continue
        text = path.read_text(encoding="utf-8")
        if token not in text:
            violations.append(f"{rel_path}: must reference shared {token} instead of a hardcoded attachment count limit")
        if stray_four_guard_re.search(text):
            violations.append(f"{rel_path}: contains stray hardcoded `4` attachment-count guard")
    return violations


def _find_chat_outbox_recovery_violations(
    remote_store_src: str,
    phone_remote_src: str,
    embedded_tailnet_src: str,
    settings_view_src: str,
    desktop_conn_src: str,
) -> list[str]:
    """Falsifiable call-site and lifecycle contract checks for chat outbox disconnect recovery,
    background outbox delivery, long-foreground breakDERP coalescing, and diagnostics export.
    """
    violations: list[str] = []

    store_funcs = {name: body for name, _, body in _extract_swift_functions(remote_store_src)}
    for fn_name in ("stopActiveNetworkTasks", "noteTransportRecovery", "cancelBackgroundOutboxDelivery"):
        body = store_funcs.get(fn_name)
        if not body or not _has_swift_call_site(body, "cancelPendingAttachmentUploads"):
            violations.append(
                f"RemoteTaskStore.swift: {fn_name}() must invoke cancelPendingAttachmentUploads(...)"
            )
    submit_body = store_funcs.get("submit")
    if not submit_body or "pendingAttachmentUploads" not in _strip_swift_comments_and_strings(submit_body):
        violations.append("RemoteTaskStore.swift: submit() must register in-flight uploads in pendingAttachmentUploads")

    bg_body = store_funcs.get("deliverPendingInBackground")
    if not bg_body:
        violations.append("RemoteTaskStore.swift: missing deliverPendingInBackground()")
    else:
        bg_clean = _strip_swift_comments_and_strings(bg_body)
        if not re.search(r"\bguard\s+observing\s*==\s*nil\b", bg_clean):
            violations.append("RemoteTaskStore.swift: deliverPendingInBackground() must guard `observing == nil`")
        if not re.search(r"\binFlightSubmissions\s*\.\s*isEmpty\b", bg_clean):
            violations.append("RemoteTaskStore.swift: deliverPendingInBackground() must yield when submissions are in flight")

    req_body = store_funcs.get("request")
    if not req_body or not re.search(r"AgentClientError\s*\.\s*http\s*\(\s*408\b", _strip_swift_comments_and_strings(req_body)):
        violations.append("RemoteTaskStore.swift: request() must isolate HTTP 408 on healthy live SSE")

    if not store_funcs.get("outboxDiagnosticsSummary"):
        violations.append("RemoteTaskStore.swift: missing outboxDiagnosticsSummary()")

    phone_funcs = {name: body for name, _, body in _extract_swift_functions(phone_remote_src)}
    fg_body = phone_funcs.get("foreground")
    if not fg_body:
        violations.append("PhoneRemoteAgent.swift: missing foreground()")
    else:
        fg_clean = _strip_swift_comments_and_strings(fg_body)
        wake_pos = fg_clean.find("resumeForForeground(")
        store_fg_pos = fg_clean.find("store.foreground(")
        if wake_pos == -1 or store_fg_pos == -1 or wake_pos >= store_fg_pos:
            violations.append(
                "PhoneRemoteAgent.swift: foreground() must call resumeForForeground(...) BEFORE store.foreground()"
            )
    if not _has_swift_call_site(phone_remote_src, "noteTransportRecovery") or "onTransportReset" not in _strip_swift_comments_and_strings(phone_remote_src):
        violations.append(
            "PhoneRemoteAgent.swift: must wire tailnet.onTransportReset to store?.noteTransportRecovery()"
        )

    bg_refresh_body = phone_funcs.get("refreshInboxInBackground")
    if not bg_refresh_body or not _has_swift_call_site(bg_refresh_body, "deliverPendingInBackground"):
        violations.append("PhoneRemoteAgent.swift: refreshInboxInBackground() must drain pending outbox via deliverPendingInBackground()")
    if bg_refresh_body and not re.search(r"\bguard\b[^\n{]*\bisObserving\b", _strip_swift_comments_and_strings(bg_refresh_body)):
        violations.append("PhoneRemoteAgent.swift: refreshInboxInBackground() must guard `!store.isObserving` before transport resets")

    cleaned_phone = _strip_swift_comments_and_strings(phone_remote_src)
    cd_match = re.search(r"\bPhoneContextDelivery\s*\(", cleaned_phone)
    cd_ext = _extract_balanced_parens(cleaned_phone, cd_match.end() - 1) if cd_match else None
    cd_args = cd_ext[0] if cd_ext else ""
    if "hasPendingOutboxDelivery" not in cd_args or not _has_swift_call_site(cd_args, "deliverPendingInBackground"):
        violations.append(
            "PhoneRemoteAgent.swift: PhoneContextDelivery must check hasPendingOutboxDelivery and invoke deliverPendingInBackground()"
        )

    tailnet_funcs = {name: body for name, _, body in _extract_swift_functions(embedded_tailnet_src)}
    if "resumeForForeground" not in tailnet_funcs or "recoverTransport" not in tailnet_funcs:
        violations.append("EmbeddedTailnet.swift: missing resumeForForeground(peer:) or recoverTransport(peer:)")
    recover_body = tailnet_funcs.get("recoverTransport", "")
    if "activeWake" not in _strip_swift_comments_and_strings(recover_body) or "transportResetEpoch" not in _strip_swift_comments_and_strings(recover_body):
        violations.append(
            "EmbeddedTailnet.swift: recoverTransport() must coalesce concurrent wakes via activeWake and fence retries with transportResetEpoch"
        )

    if not _has_swift_call_site(settings_view_src, "outboxDiagnosticsSummary"):
        violations.append("SettingsView.swift: iOS diagnostics upload must merge store.outboxDiagnosticsSummary()")
    if not _has_swift_call_site(desktop_conn_src, "outboxDiagnosticsSummary"):
        violations.append("DesktopModelConnection.swift: macOS diagnostics upload must merge store.outboxDiagnosticsSummary()")

    return violations


def _find_mobile_chat_delivery_fundamentals_violations(
    momo_bridge_go: str,
    embedded_tailnet_swift: str,
    tailnet_transport_swift: str,
    relay_transport_swift: str,
    priority_gate_swift: str,
    phone_runtime_swift: str,
    context_server_py: str,
    momo_memory_py: str,
    diagnostics_bundle_py: str,
    tailnet_diag_swift: str,
) -> list[str]:
    """Falsifiable structural checks for fundamental mobile chat delivery architecture."""
    violations: list[str] = []

    # 1. Go TsnetMoMoWake must dispatch UDP STUN (`restun`) asynchronously, and dead loopback proxy / sync FFI must stay deleted.
    if "func runMoMoWakeActions(" not in momo_bridge_go or "go func()" not in momo_bridge_go:
        violations.append(
            "momo_client_bridge.go: TsnetMoMoWake must delegate to runMoMoWakeActions with async restun goroutine"
        )
    for forbidden_go in ("TsnetMoMoEnsureClientProxy", "TsnetMoMoPing", "httputil.ReverseProxy", "TsnetMoMoStreamOpenWithID", "TsnetMoMoResetLane"):
        if forbidden_go in momo_bridge_go:
            violations.append(
                f"momo_client_bridge.go: dead legacy symbol `{forbidden_go}` must remain deleted"
            )

    # 2. Single direct-FFI EmbeddedTailnet path: no dead legacy URLSession/TailnetChunkStream loopback bridge,
    #    no external URLSession HomeDERPHealthPolicy poller, and unified wake + idle 1.5s optimistic hedge.
    clean_tailnet = _strip_swift_comments_and_strings(embedded_tailnet_swift)
    clean_transport = _strip_swift_comments_and_strings(tailnet_transport_swift)
    for forbidden in ("connectedSession", "makeFreshProbeRequest", "TailnetChunkStream", "HomeDERPHealthPolicy", "checkHomeDERPHealthOnce"):
        if re.search(rf"\b{forbidden}\b", clean_tailnet) or re.search(rf"\b{forbidden}\b", clean_transport):
            violations.append(
                f"EmbeddedTailnet/Transport: dead legacy symbol `{forbidden}` must remain deleted"
            )
    if "openWithHedge(" not in clean_tailnet or "idleHedgeThreshold" not in clean_tailnet:
        violations.append(
            "EmbeddedTailnet.swift: must implement unified wake + idle 1.5s optimistic hedge (openWithHedge + idleHedgeThreshold)"
        )

    # 3. Unbypassable TransportPriorityGate wired into EmbeddedTailnetTransport, RelayTransport, and PhoneRuntime.
    if "public actor TransportPriorityGate" not in priority_gate_swift:
        violations.append("TransportPriorityGate.swift: missing public actor TransportPriorityGate")
    if "waitForBackgroundSlot()" not in clean_transport or "waitForBackgroundSlot()" not in _strip_swift_comments_and_strings(relay_transport_swift):
        violations.append(
            "EmbeddedTailnetTransport.swift & RelayTransport.swift: both transports must enforce TransportPriorityGate.waitForBackgroundSlot()"
        )
    if "remoteAgent?.active == true && remoteAgent?.store?.hasPendingForegroundChatSync == true" not in _strip_swift_comments_and_strings(phone_runtime_swift):
        violations.append(
            "PhoneRuntime.swift: AudioUploadCoordinator shouldYieldForPriorityTransfer must gate hasPendingForegroundChatSync on remoteAgent?.active == true"
        )

    # 4. Strict CQRS pure-read GET /v1/life-illustrations/*: never run illustrations.reconcile(store) on GET.
    try:
        ctx_ast = ast.parse(context_server_py)
    except SyntaxError as exc:
        violations.append(f"context_server.py: syntax error: {exc}")
    else:
        for node in ast.walk(ctx_ast):
            if isinstance(node, ast.If) and isinstance(node.test, ast.Call):
                call = node.test
                if (
                    isinstance(call.func, ast.Attribute)
                    and call.func.attr == "startswith"
                    and call.args
                    and isinstance(call.args[0], ast.Constant)
                    and call.args[0].value == "/v1/life-illustrations/"
                ):
                    for stmt in node.body:
                        if isinstance(stmt, ast.Expr) and isinstance(stmt.value, ast.Call):
                            if isinstance(stmt.value.func, ast.Attribute) and stmt.value.func.attr == "reconcile":
                                violations.append(
                                    "context_server.py: GET /v1/life-illustrations/* must be a pure read without synchronous illustrations.reconcile(store)"
                                )
                        if isinstance(stmt, ast.If):
                            for sub in stmt.orelse:
                                for inner in ast.walk(sub):
                                    if isinstance(inner, ast.Call) and isinstance(inner.func, ast.Attribute) and inner.func.attr == "reconcile":
                                        violations.append(
                                            "context_server.py: read-only GET branch under /v1/life-illustrations/ must never invoke reconcile()"
                                        )

    # 5. Persisted memory delta manifests (.memory-revision-index.json) without full-cache .clear() cliff.
    if ".memory-revision-index.json" not in momo_memory_py or "_MEMORY_LIST_CACHE.clear()" in momo_memory_py:
        violations.append(
            "momo_memory.py: must persist bounded memory revision manifests to .memory-revision-index.json without _MEMORY_LIST_CACHE.clear()"
        )

    # 6. Dual-side Tailnet route/link/wake observability in diagnostics bundles.
    if '"recent_links"' not in diagnostics_bundle_py or '"recent_routes"' not in diagnostics_bundle_py:
        violations.append(
            "diagnostics_bundle.py: network-timing-summary.json must export redacted recent_links and recent_routes"
        )
    if "func compactSummary()" not in tailnet_diag_swift:
        violations.append(
            "TailnetDiagnostics.swift: must expose compactSummary() for client-diagnostics upload"
        )

    return violations


def _find_transient_transport_error_misuse_violations(source: str, rel_path: str) -> list[str]:
    """Reject Swift type-checks or casts on `TransientTransportError` that skip `.isTransientTransportFailure`."""
    if "TransientTransportError" not in source:
        return []
    cleaned = _strip_swift_comments_and_strings(source)
    if "TransientTransportError" not in cleaned:
        return []
    violations: list[str] = []

    for m in re.finditer(r"\bis\s+(?:any\s+)?TransientTransportError\b", cleaned):
        lineno = cleaned.count("\n", 0, m.start()) + 1
        violations.append(
            f"{rel_path}:{lineno}: avoid `is TransientTransportError` — conformance does not imply every case "
            "is transient (cast via `as? any TransientTransportError` and inspect `.isTransientTransportFailure`)"
        )

    for m in re.finditer(r"\bas[?!]\s+(?:any\s+)?TransientTransportError\b", cleaned):
        lineno = cleaned.count("\n", 0, m.start()) + 1
        line_start = cleaned.rfind("\n", 0, m.start()) + 1
        prefix = cleaned[line_start : m.start()]
        suffix = cleaned[m.end() : m.end() + 600]
        discarded = bool(re.search(r"\blet\s+_\s*=|\bcase\s+_\s+$", prefix))
        nil_checked = bool(re.match(r"\s*\)*\s*[!=]=\s*nil\b", suffix))
        reads_predicate = "isTransientTransportFailure" in suffix
        if discarded or nil_checked or not reads_predicate:
            violations.append(
                f"{rel_path}:{lineno}: cast to `TransientTransportError` must inspect `.isTransientTransportFailure` "
                "(permanent auth/config/size errors conform to the protocol and return false)"
            )

    return violations


_HTTP_STATUS_LITERAL_RE = re.compile(r"\b(?:400|401|403|404|408|413|429|500|502|503|504)\b")


def _find_unscoped_access_denied_violations(source: str, rel_path: str) -> list[str]:
    """Require client checks on `\"access_denied\"` to constrain HTTP status (e.g. 503).

    `Apps/MacApp/Access/access_server.py` emits `code == \"access_denied\"` for every `web.HTTPException`
    (401, 404, 413, 503), so matching `\"access_denied\"` without a status check misreports auth/not-found/too-large
    failures as Mac remote-access-disabled.
    """
    if '"access_denied"' not in source:
        return []
    cleaned = _strip_c_style_comments(source)
    if '"access_denied"' not in cleaned:
        return []
    violations: list[str] = []

    for m in re.finditer(r'"access_denied"', cleaned):
        pos = m.start()
        lineno = cleaned.count("\n", 0, pos) + 1

        # 1. Inspect the immediate condition/statement containing `"access_denied"`,
        #    stopping at statement/branch boundaries (`;`, `{`, `}`, top-level `:`, top-level `->`)
        #    so an earlier sibling `case 503:` / `503 ->` cannot bleed into a later branch.
        stmt_start = pos
        pdepth = 0
        while stmt_start > 0:
            prev = cleaned[stmt_start - 1]
            if prev == ")":
                pdepth += 1
            elif prev == "(":
                pdepth = max(0, pdepth - 1)
            elif pdepth == 0 and prev in ";{}:":
                break
            elif pdepth == 0 and stmt_start >= 2 and cleaned[stmt_start - 2 : stmt_start] == "->":
                break
            stmt_start -= 1
        stmt_end = m.end()
        while stmt_end < len(cleaned) and cleaned[stmt_end] not in "{;":
            if cleaned[stmt_end] == "\n":
                # Allow multi-line `if status == 503,\n   code == "access_denied"` conditions,
                # stopping once we reach the opening `{` or next line after a `:` / `->`.
                prev_chunk = cleaned[m.end() : stmt_end]
                if ":" in prev_chunk or "->" in prev_chunk:
                    break
            stmt_end += 1
        stmt = cleaned[stmt_start:stmt_end]
        if _HTTP_STATUS_LITERAL_RE.search(stmt):
            continue

        # 2. Walk backward to check an enclosing switch/when branch (`case 503:` / `503 ->`)
        #    or up to 2 enclosing block headers (`if status == 503 { ... }`), stopping at `func`/`fun`.
        scoped = False
        depth = 0
        checked_case_at_depth0 = False
        enclosing_headers = 0
        i = stmt_start - 1
        while i >= 0:
            ch = cleaned[i]
            if ch == "}":
                depth += 1
            elif ch == "{":
                if depth > 0:
                    depth -= 1
                else:
                    # Before stepping out of this `{`, inspect the nearest `case ...:` / `... ->`
                    # inside this block between `i + 1` and `stmt_start`.
                    if not checked_case_at_depth0:
                        checked_case_at_depth0 = True
                        # Strip inner `{...}` blocks so sibling nested blocks don't confuse case matching.
                        inner_slice = cleaned[i + 1 : stmt_start]
                        flat_chars: list[str] = []
                        b = 0
                        for c in inner_slice:
                            if c == "{":
                                b += 1
                            elif c == "}":
                                b = max(0, b - 1)
                            elif b == 0:
                                flat_chars.append(c)
                        flat_inner = "".join(flat_chars)
                        case_matches = list(
                            re.finditer(
                                r"\bcase\b[^:\n]*:|\bdefault\s*:|^\s*[^\n]*->",
                                flat_inner,
                                flags=re.MULTILINE,
                            )
                        )
                        if case_matches and _HTTP_STATUS_LITERAL_RE.search(case_matches[-1].group(0)):
                            scoped = True
                            break

                    # Check the enclosing block's header preceding `{`.
                    hdr_start = i
                    while hdr_start > 0 and cleaned[hdr_start - 1] not in ";{}":
                        hdr_start -= 1
                    header = cleaned[hdr_start:i]
                    if re.search(r"\b(?:func|fun)\s+", header):
                        break
                    if _HTTP_STATUS_LITERAL_RE.search(header):
                        scoped = True
                        break
                    enclosing_headers += 1
                    if enclosing_headers >= 2:
                        break
            i -= 1

        if not scoped:
            violations.append(
                f"{rel_path}:{lineno}: unscoped `\"access_denied\"` check without HTTP status guard "
                "(access_server.py emits code='access_denied' for 401/404/413/503 alike; pair with status == 503)"
            )

    return violations


def _find_dream_location_timeline_parity_violations(
    daily_review_src: str,
    personal_context_src: str,
    superagent_runtime_src: str,
) -> list[str]:
    """Ensure Dream receives domain-free location timelines on parity with health/acoustics,
    memory curation supports progressive cross-day evidence convergence, and runtime prompts
    forbid silently substituting generic population priors for unknown personal constraints.
    """
    violations: list[str] = []

    try:
        dr_tree = ast.parse(daily_review_src, filename="daily_review.py")
    except SyntaxError as exc:
        return [f"daily_review.py syntax error: {exc}"]

    fn_map = {
        node.name: node
        for node in dr_tree.body
        if isinstance(node, ast.FunctionDef)
    }
    if "_location_timeline_summary" not in fn_map:
        violations.append("daily_review.py: missing `_location_timeline_summary` helper for Dream visits parity")

    for fn_name in ("enqueue", "prompt"):
        fn_node = fn_map.get(fn_name)
        if fn_node is None:
            violations.append(f"daily_review.py: missing `{fn_name}`")
            continue
        calls = {
            call.func.id
            for call in ast.walk(fn_node)
            if isinstance(call, ast.Call) and isinstance(call.func, ast.Name)
        }
        str_lits = {
            c.value
            for c in ast.walk(fn_node)
            if isinstance(c, ast.Constant) and isinstance(c.value, str)
        }
        if "_location_timeline_summary" not in calls or "location_timeline_summary" not in str_lits:
            violations.append(
                f"daily_review.py:{fn_name}: must call `_location_timeline_summary` and attach `location_timeline_summary`"
            )

    try:
        pc_tree = ast.parse(personal_context_src, filename="personal_context.py")
    except SyntaxError as exc:
        return violations + [f"personal_context.py syntax error: {exc}"]
    pc_instruction = ""
    for node in pc_tree.body:
        if isinstance(node, ast.Assign):
            for tgt in node.targets:
                if isinstance(tgt, ast.Name) and tgt.id == "INSTRUCTION":
                    if isinstance(node.value, ast.Constant) and isinstance(node.value.value, str):
                        pc_instruction = node.value.value
    if "渐进式证据收敛" not in pc_instruction:
        violations.append(
            "personal_context.py: INSTRUCTION must declare progressive cross-day evidence convergence (`渐进式证据收敛`)"
        )

    try:
        rt_tree = ast.parse(superagent_runtime_src, filename="superagent_runtime.py")
    except SyntaxError as exc:
        return violations + [f"superagent_runtime.py syntax error: {exc}"]
    comm_text = ""
    for node in rt_tree.body:
        if isinstance(node, ast.Assign):
            for tgt in node.targets:
                if isinstance(tgt, ast.Name) and tgt.id == "MOMO_PROMPT_CONFIG" and isinstance(node.value, ast.Dict):
                    for k_node, v_node in zip(node.value.keys, node.value.values):
                        if (
                            isinstance(k_node, ast.Constant)
                            and k_node.value == "communication"
                            and isinstance(v_node, ast.Constant)
                            and isinstance(v_node.value, str)
                        ):
                            comm_text = v_node.value
    if "不拿大众默认先验代填空白" not in comm_text:
        violations.append(
            "superagent_runtime.py: MOMO_PROMPT_CONFIG['communication'] must enforce general anti-population-prior discipline (`不拿大众默认先验代填空白`)"
        )

    return violations


def _find_recording_summary_identity_violations(
    recording_summary_src: str,
    context_store_src: str,
    life_illustrations_src: str,
) -> list[str]:
    """Ensure recording summary identity uses single canonical `content_fingerprint` across
    recording_summary, context_store, and life_illustrations, and `list_sources` verifies
    source revision parity before slicing cached skeleton spans."""
    violations: list[str] = []
    try:
        rs_tree = ast.parse(recording_summary_src, filename="recording_summary.py")
        cs_tree = ast.parse(context_store_src, filename="context_store.py")
        li_tree = ast.parse(life_illustrations_src, filename="life_illustrations.py")
    except SyntaxError as exc:
        return [f"recording summary python syntax error: {exc}"]

    rs_fns = {n.name: n for n in rs_tree.body if isinstance(n, ast.FunctionDef)}
    enqueue_node = rs_fns.get("enqueue")
    if enqueue_node is None or "content_fingerprint(" not in (ast.get_source_segment(recording_summary_src, enqueue_node) or ""):
        violations.append("recording_summary.py:enqueue: must compute canonical `content_fingerprint(text)`")

    cs_cls = next((n for n in cs_tree.body if isinstance(n, ast.ClassDef) and n.name == "ContextStore"), None)
    cs_methods = {n.name: n for n in cs_cls.body if isinstance(n, ast.FunctionDef)} if cs_cls else {}
    ls_src = ast.get_source_segment(context_store_src, cs_methods["list_sources"]) if "list_sources" in cs_methods else ""
    if "SELECT revision, payload FROM sources" not in (ls_src or "") or 'prow["revision"] != rev' not in (ls_src or ""):
        violations.append("context_store.py:list_sources: must verify `prow['revision'] == rev` before slicing cached skeleton spans")
    if "content_fingerprint(" not in (ls_src or ""):
        violations.append("context_store.py:list_sources: must use canonical `content_fingerprint`")

    li_fns = {n.name: n for n in li_tree.body if isinstance(n, ast.FunctionDef)}
    ev_src = ast.get_source_segment(life_illustrations_src, li_fns["evidence_for"]) if "evidence_for" in li_fns else ""
    if "content_fingerprint(" not in (ev_src or ""):
        violations.append("life_illustrations.py:evidence_for: must resolve summaries via canonical `content_fingerprint`")
    return violations


def _find_mobile_summary_cache_sync_violations(
    recording_summary_src: str,
    context_server_src: str,
    access_server_src: str,
    rtc_transport_src: str,
    tailnet_diag_src: str,
    summary_client_src: str,
    phone_summaries_src: str,
    timeline_model_src: str,
    phone_remote_src: str,
    android_context_store_src: str,
    android_view_model_src: str,
) -> list[str]:
    """Ensure mobile recording summary caching & proactive incremental sync stay intact across
    Mac Python, iPhone Swift, and Android Kotlin."""
    violations: list[str] = []
    try:
        rs_tree = ast.parse(recording_summary_src, filename="recording_summary.py")
    except SyntaxError as exc:
        return [f"recording_summary.py syntax error: {exc}"]

    rs_fns = {n.name: n for n in rs_tree.body if isinstance(n, ast.FunctionDef)}
    ensure_src = ast.get_source_segment(recording_summary_src, rs_fns["ensure_schema"]) if "ensure_schema" in rs_fns else ""
    if "recording_summaries_state_finished" not in (ensure_src or ""):
        violations.append("recording_summary.py:ensure_schema: must create `recording_summaries_state_finished` index")

    feed_node = rs_fns.get("list_completed_summaries")
    feed_src = ast.get_source_segment(recording_summary_src, feed_node) if feed_node is not None else ""
    if feed_node is None or "(finished, rowid) > (?, ?)" not in (feed_src or "") or "math.isfinite(cursor_ts)" not in (feed_src or ""):
        violations.append("recording_summary.py:list_completed_summaries: must paginate by `(finished, rowid) > (?, ?)` and validate `math.isfinite(cursor_ts)`")

    if "completed_summaries_watermark" not in rs_fns:
        violations.append("recording_summary.py: must define `completed_summaries_watermark`")

    if '"/v1/summaries/completed"' not in context_server_src or '"summaries_watermark"' not in context_server_src:
        violations.append("context_server.py: must serve `/v1/summaries/completed` and expose `summaries_watermark` in `/v1/status`")

    if access_server_src.count("'/context/v1/summaries/completed'") < 2:
        violations.append("access_server.py: must allowlist `'/context/v1/summaries/completed'` in both gzip and phone-link.log routes")

    if "'/v1/summaries/completed'" not in rtc_transport_src:
        violations.append("rtc_transport.py: must allowlist `'/v1/summaries/completed'` for WebRTC transport")

    if '"/context/v1/summaries/completed"' not in tailnet_diag_src:
        violations.append("TailnetDiagnostics.swift: must allowlist `/context/v1/summaries/completed` route observability")

    if "completedRecordingSummariesFeed(" not in summary_client_src or '"X-MoMo-Prefetch"' not in summary_client_src:
        violations.append("RecordingSummaryClient.swift: must implement `completedRecordingSummariesFeed` with `X-MoMo-Prefetch` lane header")

    if (
        "byFingerprint" not in phone_summaries_src
        or "completedCursor" not in phone_summaries_src
        or "func cachedSummaries(forFingerprints" not in phone_summaries_src
        or "func syncCompletedSummaries(" not in phone_summaries_src
        or "completedSyncTask" not in phone_summaries_src
    ):
        violations.append("PhoneRecordingSummaries.swift: must maintain fingerprint-indexed disk cache and single-flight `syncCompletedSummaries`")

    if (
        "cachedSummariesByFingerprint" not in timeline_model_src
        or "let summaries: [String: String]?" not in timeline_model_src
        or "prefetchSummaries(" not in timeline_model_src
    ):
        violations.append("TimelineModel.swift: must support fingerprint lookup, persist summaries in `timeline-cache-v1.json`, and prefetch adjacent days")

    if phone_remote_src.count("syncCompletedSummaries(") < 3:
        violations.append("PhoneRemoteAgent.swift: must proactively trigger `syncCompletedSummaries` across connect, SSE `.summaries`, and background delivery")

    if (
        '"sources-cache-v1.json"' not in android_context_store_src
        or "decoded.workspaceID != connection.workspaceID" not in android_context_store_src
    ):
        violations.append("Android ContextStore.kt: must persist workspace-scoped `sources-cache-v1.json` for offline transcripts & summaries")

    if '"summaries"' not in android_view_model_src:
        violations.append("Android AppViewModel.kt: must refresh sources on `summaries` SSE invalidation")

    return violations


_MESSAGES_PAYLOAD_UPDATE_RE = re.compile(
    r"\bUPDATE\s+messages\s+SET\b[^;]*\b(attachments_json|content|confirmation_json|notification_kind)\b",
    re.IGNORECASE | re.DOTALL,
)
_MESSAGES_SINGLE_ROW_WHERE_RE = re.compile(
    r"\bWHERE\b[^;]*\b(id|source_key|seq)\s*=",
    re.IGNORECASE | re.DOTALL,
)
_CONVERSATION_EVENTS_MUTATION_RE = re.compile(
    r"\b(UPDATE|DELETE\s+FROM)\s+conversation_events\b",
    re.IGNORECASE,
)


def _eval_sql_string_expr(expr: ast.AST, local_strings: dict[str, str]) -> str | None:
    """Resolve static SQL strings passed directly, concatenated, or bound to a local variable."""
    if isinstance(expr, ast.Constant) and isinstance(expr.value, str):
        return expr.value
    if isinstance(expr, ast.Name):
        return local_strings.get(expr.id)
    if isinstance(expr, ast.BinOp) and isinstance(expr.op, ast.Add):
        left = _eval_sql_string_expr(expr.left, local_strings)
        right = _eval_sql_string_expr(expr.right, local_strings)
        if left is not None and right is not None:
            return left + right
    if isinstance(expr, ast.JoinedStr):
        parts = [
            v.value if isinstance(v, ast.Constant) and isinstance(v.value, str) else " ? "
            for v in expr.values
        ]
        return "".join(parts)
    return None


def _find_conversation_events_migration_parity_violations(conv_store_src: str) -> list[str]:
    """Ensure bulk `messages` payload migrations in `conversation_store.py` also reconcile
    `conversation_events` (`kind='message.created'`), which permanently snapshots formatted
    messages for SSE replay (CODING_STANDARDS.md §2).
    """
    try:
        tree = ast.parse(conv_store_src, filename="conversation_store.py")
    except SyntaxError as exc:
        return [f"conversation_store.py syntax error: {exc}"]

    # Index functions/methods by (class_name_or_none, fn_name) for one-hop/transitive helper resolution.
    fn_nodes: dict[tuple[str | None, str], ast.FunctionDef | ast.AsyncFunctionDef] = {}
    for node in tree.body:
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            fn_nodes[(None, node.name)] = node
        elif isinstance(node, ast.ClassDef):
            for child in node.body:
                if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef)):
                    fn_nodes[(node.name, child.name)] = child

    def analyze_fn(
        fn_node: ast.FunctionDef | ast.AsyncFunctionDef,
        class_name: str | None,
    ) -> tuple[bool, bool, set[tuple[str | None, str]]]:
        local_strings: dict[str, str] = {}
        has_bulk_messages_update = False
        mutates_events = False
        callees: set[tuple[str | None, str]] = set()

        def walk_stmt(stmt: ast.AST, in_loop: bool) -> None:
            nonlocal has_bulk_messages_update, mutates_events
            if isinstance(stmt, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                return
            if isinstance(stmt, ast.Assign):
                val = _eval_sql_string_expr(stmt.value, local_strings)
                if val is not None:
                    for tgt in stmt.targets:
                        if isinstance(tgt, ast.Name):
                            local_strings[tgt.id] = val
            elif isinstance(stmt, ast.AnnAssign) and stmt.value is not None and isinstance(stmt.target, ast.Name):
                val = _eval_sql_string_expr(stmt.value, local_strings)
                if val is not None:
                    local_strings[stmt.target.id] = val

            for expr in _walk_without_nested_stmts(stmt):
                if not isinstance(expr, ast.Call):
                    continue
                if isinstance(expr.func, ast.Attribute):
                    attr = expr.func.attr
                    if attr in {"execute", "executemany", "executescript"} and expr.args:
                        sql = _eval_sql_string_expr(expr.args[0], local_strings)
                        if sql:
                            if _CONVERSATION_EVENTS_MUTATION_RE.search(sql):
                                mutates_events = True
                            if _MESSAGES_PAYLOAD_UPDATE_RE.search(sql):
                                is_single_row = bool(_MESSAGES_SINGLE_ROW_WHERE_RE.search(sql))
                                if in_loop or attr == "executemany" or not is_single_row:
                                    has_bulk_messages_update = True
                    elif isinstance(expr.func.value, ast.Name) and expr.func.value.id == "self" and class_name:
                        if (class_name, attr) in fn_nodes:
                            callees.add((class_name, attr))
                elif isinstance(expr.func, ast.Name):
                    if (None, expr.func.id) in fn_nodes:
                        callees.add((None, expr.func.id))

            next_in_loop = in_loop or isinstance(stmt, (ast.For, ast.AsyncFor, ast.While))
            for field_name in ("body", "orelse", "finalbody"):
                for sub in getattr(stmt, field_name, []) or []:
                    walk_stmt(sub, next_in_loop)
            for handler in getattr(stmt, "handlers", []) or []:
                for sub in handler.body:
                    walk_stmt(sub, next_in_loop)
            for case in getattr(stmt, "cases", []) or []:
                for sub in case.body:
                    walk_stmt(sub, next_in_loop)

        for body_stmt in fn_node.body:
            walk_stmt(body_stmt, False)
        return has_bulk_messages_update, mutates_events, callees

    analyzed = {key: analyze_fn(node, key[0]) for key, node in fn_nodes.items()}

    def reaches_events_mutation(start: tuple[str | None, str]) -> bool:
        seen: set[tuple[str | None, str]] = set()
        stack = [start]
        while stack:
            cur = stack.pop()
            if cur in seen or cur not in analyzed:
                continue
            seen.add(cur)
            _, mutates, callees = analyzed[cur]
            if mutates:
                return True
            stack.extend(callees - seen)
        return False

    violations: list[str] = []
    for (cls_name, fn_name), (is_bulk, _, _) in analyzed.items():
        if is_bulk and not reaches_events_mutation((cls_name, fn_name)):
            qual = f"{cls_name}.{fn_name}" if cls_name else fn_name
            violations.append(
                f"conversation_store.py:{qual}: bulk `UPDATE messages` payload rewrite must also "
                "reconcile `conversation_events` (`kind='message.created'`) so pre-upgrade SSE replay "
                "cannot restore stale inline payloads"
            )
    return violations


def _find_attachment_preview_hygiene_violations(
    attachment_swift: str,
    presentation_swift: str,
    android_attachment_viewer_kt: str | None = None,
) -> list[str]:
    """Enforce CODING_STANDARDS.md §5 Large-Payload Attachment Preview & §3 Honest Loading UI:
    1. `AgentAttachment.isImmersiveStory` scans only a bounded header `.prefix(...)`, never full `text.lowercased()`.
    2. `ClientAttachmentPreview.prepareExportFile` offloads `writeTemporaryExportFile()` inside `Task.detached`.
    3. `ClientAttachmentPreview` keys async loading with `.task(id: ...)` tied to `attachment.id`.
    4. Any `ClientAttachmentPreview` view rendering `ProgressView` alongside `remoteLoadFailed` must gate
       the spinner on `loadingRemote` rather than an unconditional `else` fallback.
    5. Any `#if os(macOS)` Story container rendering native loading/retry UI on a dark charcoal surface
       must set `.preferredColorScheme(.dark)`.
    6. Android `AttachmentViewer.kt` (when present) must not fall back to `attachment.preview` on `action == "export"`,
       and must not suppress `loadFailed` retry UI via an unguarded top-level `&& attachment.preview == null`.
    """
    violations: list[str] = []

    # 1. Bounded prefix scan in AgentAttachment.isImmersiveStory
    story_prop = re.search(r"\bvar\s+isImmersiveStory\s*:\s*Bool\s*\{", attachment_swift)
    story_block = _extract_brace_block(attachment_swift, story_prop.end() - 1) if story_prop else None
    if not story_block:
        violations.append("AgentAttachment.swift: missing `var isImmersiveStory: Bool`")
    else:
        story_code = _strip_swift_comments_and_strings(story_block[0])
        if ".prefix(" not in story_code:
            violations.append(
                "AgentAttachment.swift:isImmersiveStory: must scan a bounded header `.prefix(...)` "
                "instead of the entire multi-MB document"
            )
        if re.search(r"\btext\s*\.\s*lowercased\s*\(", story_code):
            violations.append(
                "AgentAttachment.swift:isImmersiveStory: must not call full-string `text.lowercased()`"
            )

    # Locate struct ClientAttachmentPreview { ... }
    preview_match = re.search(r"\bstruct\s+ClientAttachmentPreview\b[^{]*\{", presentation_swift)
    preview_extracted = _extract_brace_block(presentation_swift, preview_match.end() - 1) if preview_match else None
    if not preview_extracted:
        violations.append("AttachmentPresentation.swift: missing `struct ClientAttachmentPreview`")
        return violations
    preview_block = preview_extracted[0]
    preview_code = _strip_swift_comments_and_strings(preview_block)

    # 2. Off-MainActor export in prepareExportFile
    export_match = re.search(r"\bfunc\s+prepareExportFile\b[^{]*\{", preview_block)
    export_extracted = _extract_brace_block(preview_block, export_match.end() - 1) if export_match else None
    if not export_extracted:
        violations.append("AttachmentPresentation.swift:ClientAttachmentPreview: missing `prepareExportFile`")
    else:
        export_code = _strip_swift_comments_and_strings(export_extracted[0])
        detached_match = re.search(r"\bTask\s*\.\s*detached\b[^{]*\{", export_code)
        detached_block = _extract_brace_block(export_code, detached_match.end() - 1) if detached_match else None
        if not detached_block or "writeTemporaryExportFile(" not in detached_block[0]:
            violations.append(
                "AttachmentPresentation.swift:prepareExportFile: must offload `writeTemporaryExportFile()` "
                "inside `Task.detached`"
            )

    # 3. Identity-keyed .task(id:) invoking loadAndPrepareAttachment()
    task_id_hits = list(re.finditer(r"\.\s*task\s*\(\s*id\s*:\s*([^)]+)\)\s*\{", preview_code))
    keyed_loader_ok = False
    for m in task_id_hits:
        task_body_ex = _extract_brace_block(preview_code, m.end() - 1)
        if not task_body_ex or "loadAndPrepareAttachment(" not in task_body_ex[0]:
            continue
        id_expr = m.group(1).strip()
        if "attachment.id" in id_expr:
            keyed_loader_ok = True
            break
        ident_match = re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", id_expr)
        if ident_match:
            prop_m = re.search(rf"\bvar\s+{re.escape(id_expr)}\s*:[^={{]+\{{", preview_block)
            prop_ex = _extract_brace_block(preview_block, prop_m.end() - 1) if prop_m else None
            if prop_ex and "attachment.id" in prop_ex[0]:
                keyed_loader_ok = True
                break
    if not keyed_loader_ok:
        violations.append(
            "AttachmentPresentation.swift:ClientAttachmentPreview: must launch `loadAndPrepareAttachment()` "
            "from `.task(id:)` keyed on `attachment.id`"
        )

    # 4. Honest loading vs failure UI separation in ClientAttachmentPreview view helpers
    view_decl_re = re.compile(
        r"\b(?:var\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*some\s+View|func\s+([A-Za-z_][A-Za-z0-9_]*)\s*\([^)]*\)\s*->\s*some\s+View)\s*\{"
    )
    for m in view_decl_re.finditer(preview_block):
        member_name = m.group(1) or m.group(2)
        member_ex = _extract_brace_block(preview_block, m.end() - 1)
        if not member_ex:
            continue
        member_code = _strip_swift_comments_and_strings(member_ex[0])
        if "remoteLoadFailed" in member_code and "ProgressView" in member_code:
            if "loadingRemote" not in member_code:
                violations.append(
                    f"AttachmentPresentation.swift:ClientAttachmentPreview.{member_name}: "
                    "must gate `ProgressView` on `loadingRemote` (never fall through from `remoteLoadFailed == false` "
                    "to an active spinner when no load is in flight; CODING_STANDARDS.md §3/§5)"
                )
            else:
                # Even when `loadingRemote` appears elsewhere in the helper, disallow
                # `if remoteLoadFailed { ... } else { ... ProgressView ... }` without an `else if` condition.
                for failed_if in re.finditer(r"\bif\s+remoteLoadFailed\b[^{]*\{", member_code):
                    then_ex = _extract_brace_block(member_code, failed_if.end() - 1)
                    if not then_ex:
                        continue
                    after_then = member_code[then_ex[1] + 1 :]
                    bare_else = re.match(r"\s*else\s*\{", after_then)
                    if not bare_else:
                        continue
                    else_ex = _extract_brace_block(after_then, bare_else.end() - 1)
                    if else_ex and "ProgressView" in else_ex[0] and "loadingRemote" not in else_ex[0]:
                        violations.append(
                            f"AttachmentPresentation.swift:ClientAttachmentPreview.{member_name}: "
                            "must not render `ProgressView` inside an unguarded `else` of `if remoteLoadFailed` "
                            "without checking `loadingRemote`"
                        )
                        break

        # 5. Dark charcoal Story chrome parity on macOS when rendering native loading/retry chrome
        if member_name.startswith("immersiveStory") and "#if os(macOS)" in member_ex[0] and "#else" in member_ex[0]:
            mac_start = member_ex[0].find("#if os(macOS)")
            mac_end = member_ex[0].find("#else", mac_start)
            if mac_start != -1 and mac_end != -1:
                mac_branch = _strip_swift_comments_and_strings(member_ex[0][mac_start:mac_end])
                renders_native_loading_chrome = bool(
                    re.search(r"\bProgressView\b|\b\w*LoadingContent\b|\.buttonStyle\s*\(\s*\.bordered\b", mac_branch)
                )
                if renders_native_loading_chrome and ".preferredColorScheme(.dark)" not in mac_branch:
                    violations.append(
                        f"AttachmentPresentation.swift:ClientAttachmentPreview.{member_name}: "
                        "`#if os(macOS)` dark charcoal Story container rendering native loading/retry chrome "
                        "must set `.preferredColorScheme(.dark)`"
                    )

    # 6. Android sibling parity (AttachmentViewer.kt when present): never export thumbnail `preview` bytes
    #    under the full attachment filename/MIME and never hide retryable `loadFailed` UI behind an
    #    unguarded `&& attachment.preview == null` (Mac video deliverables always include a JPEG poster).
    if android_attachment_viewer_kt is not None:
        kt_code = _strip_c_comments(android_attachment_viewer_kt)
        export_preview_fallback_re = re.compile(
            r"(?:(?:\?:|\bpayload\s*=|\bbytes\s*=)\s*(?:resolved|attachment)\s*\.\s*preview\b"
            r"|\b(?:resolved|attachment)\s*\.\s*preview\s*\??\.\s*(?:let\s*[({][^\n;]*decodeBase64|toByteArray)"
            r"|decodeBase64\s*\(\s*(?:resolved|attachment)\s*\.\s*preview\b)"
        )
        preview_null_conjunct_re = re.compile(
            r"^(?:(?:resolved|attachment)\s*\.\s*preview\s*==\s*null"
            r"|null\s*==\s*(?:resolved|attachment)\s*\.\s*preview"
            r"|(?:resolved|attachment)\s*\.\s*preview\s*\.\s*isNullOr(?:Blank|Empty)\s*\(\s*\))$"
        )
        for if_match in re.finditer(r"\bif\s*\(", kt_code):
            cond_ex = _extract_balanced_parens(kt_code, if_match.end() - 1)
            if not cond_ex:
                continue
            cond_text, cond_end = cond_ex
            after_cond = kt_code[cond_end + 1 :]
            brace_m = re.match(r"\s*\{", after_cond)
            if not brace_m:
                continue
            body_ex = _extract_brace_block(after_cond, brace_m.end() - 1)
            if not body_ex:
                continue
            body_text = body_ex[0]
            if re.search(r'\baction\s*==\s*"export"|"export"\s*==\s*action\b', cond_text):
                if "shareAttachmentBytes(" in body_text and export_preview_fallback_re.search(body_text):
                    violations.append(
                        "AttachmentViewer.kt: export path must not fall back to `attachment.preview` "
                        "(failed remote video/document fetches would export JPEG thumbnail bytes under the original filename/MIME)"
                    )
            if "loadFailed" in cond_text and (
                "reloadNonce" in body_text or "chat_load_failed" in body_text or "chat_retry" in body_text
            ):
                if any(preview_null_conjunct_re.fullmatch(c) for c in _flatten_top_level_and_clauses(cond_text)):
                    violations.append(
                        "AttachmentViewer.kt: `loadFailed` retry dialog must not gate on unguarded "
                        "`&& attachment.preview == null` (Mac videos always carry a JPEG poster in `preview` and silently lose retry UI)"
                    )

    return violations


def _find_resumable_attachment_and_fg_delivery_violations(
    gateway_py: str,
    access_py: str,
    relay_access_py: str,
    native_relay_swift: str,
    phone_remote_swift: str,
    phone_context_delivery_swift: str,
    tailnet_transport_swift: str,
) -> list[str]:
    """Verify resumable attachment upload parity and prevent PhoneContextDelivery foreground self-sabotage.

    Guards against three empirically-proven mobile delivery regressions:
    1. `PhoneRemoteAgent` invoking 25s background `contextDelivery.request()` from foreground-only paths
       (`startAncillaryConnectedServicesNow`) or letting background `expire()` cancel foreground transfers.
    2. Missing `X-MoMo-Upload-*` passthrough headers (Access + Python/Swift Relay) or `resumable_attachment_upload`
       gateway capability.
    3. `EmbeddedTailnetTransport.canRetryBeforeResponse` silently retrying `>32 KiB` POST bodies on
       `.cannotConnectToHost` / socket errors after bytes may have left the device.
    """
    violations: list[str] = []

    if "resumable_attachment_upload=True" not in gateway_py:
        violations.append("superagent_gateway.py: CAPABILITIES must advertise resumable_attachment_upload=True")
    for hdr in ("X-MoMo-Upload-SHA256", "X-MoMo-Upload-Offset", "X-MoMo-Upload-Total"):
        if hdr not in access_py:
            violations.append(f"access_server.py: missing passthrough header {hdr!r}")
        lower = hdr.lower()
        if lower not in native_relay_swift:
            violations.append(f"NativeRelayHost.swift: missing allowedRequestHeaders entry {lower!r}")

    phone_funcs = {name: body for name, _, body in _extract_swift_functions(phone_remote_swift)}
    ancillary_body = _strip_swift_comments_and_strings(phone_funcs.get("startConnectedServices", ""))
    if not ancillary_body or "contextDelivery.request" in ancillary_body:
        violations.append(
            "PhoneRemoteAgent.swift: startConnectedServices() must exist and must not invoke 25s background "
            "contextDelivery.request() in foreground (use requestForegroundContextSync())"
        )
    fg_body = _strip_swift_comments_and_strings(phone_funcs.get("foreground", ""))
    if "contextDelivery.handOffToForeground()" not in fg_body:
        violations.append(
            "PhoneRemoteAgent.swift: foreground() must call contextDelivery.handOffToForeground() so an active "
            "25s background timer cannot expire into foreground transfers"
        )
    if "func handOffToForeground(" not in _strip_swift_comments_and_strings(phone_context_delivery_swift):
        violations.append("PhoneContextDelivery.swift: missing handOffToForeground()")

    cleaned_phone = _strip_swift_comments_and_strings(phone_remote_swift)
    cd_match = re.search(r"\bPhoneContextDelivery\s*\(", cleaned_phone)
    cd_ext = _extract_balanced_parens(cleaned_phone, cd_match.end() - 1) if cd_match else None
    cd_args = cd_ext[0] if cd_ext else ""
    cancel_match = re.search(r"\bcancel\s*:\s*\{", cd_args)
    cancel_ext = _extract_brace_block(cd_args, cancel_match.end() - 1) if cancel_match else None
    cancel_body = cancel_ext[0] if cancel_ext else ""
    if not re.search(r"\bguard\s+!self\.active\b", cancel_body):
        violations.append(
            "PhoneRemoteAgent.swift: PhoneContextDelivery cancel closure must guard `!self.active` so "
            "background expiration never kills foreground audio/context transfers"
        )

    transport_funcs = {name: body for name, _, body in _extract_swift_functions(tailnet_transport_swift)}
    retry_body = _strip_swift_comments_and_strings(transport_funcs.get("canRetryBeforeResponse", ""))
    if "isLargeBody" not in retry_body or "code != .badURL" not in retry_body:
        violations.append(
            "EmbeddedTailnetTransport.swift: canRetryBeforeResponse() must block silent retries for >32 KiB "
            "bodies on all URL/socket errors other than pre-connect .badURL / ATS"
        )

    return violations


def _find_todo_learning_provenance_violations(
    todo_learning_py: str,
    chat_feedback_py: str,
    connectors_py: str,
) -> list[str]:
    """Verify Today Todo provenance, PROACTIVE_PREFERENCES.md full-budget wiring, and scoped direct-rule guardrails."""
    violations: list[str] = []
    try:
        tl_tree = ast.parse(todo_learning_py, filename="todo_learning.py")
    except SyntaxError as exc:
        return [f"todo_learning.py syntax error: {exc}"]
    if not any(
        isinstance(n, ast.ImportFrom)
        and n.module == "chat_feedback_sources"
        and any(a.name == "PROACTIVE_PREFERENCES_HOT_MAX_CHARS" for a in n.names)
        for n in ast.walk(tl_tree)
    ):
        violations.append("todo_learning.py must import PROACTIVE_PREFERENCES_HOT_MAX_CHARS from chat_feedback_sources")
    prompt_fn = _find_func_ast(tl_tree, "build_today_todos_prompt")
    if prompt_fn is None:
        violations.append("todo_learning.py: missing build_today_todos_prompt")
    else:
        prompt_src = ast.get_source_segment(todo_learning_py, prompt_fn) or ""
        has_prefs_tuple = any(
            isinstance(n, ast.Tuple)
            and len(n.elts) >= 4
            and isinstance(n.elts[0], ast.Constant)
            and n.elts[0].value == "proactive_preferences"
            for n in ast.walk(prompt_fn)
        )
        if not has_prefs_tuple:
            violations.append("todo_learning.py: build_today_todos_prompt must wire proactive_preferences into the context pack")
        if "PROACTIVE_PREFERENCES_HOT_MAX_CHARS" not in prompt_src:
            violations.append("todo_learning.py: build_today_todos_prompt must size proactive_preferences with PROACTIVE_PREFERENCES_HOT_MAX_CHARS")

    try:
        cf_tree = ast.parse(chat_feedback_py, filename="chat_feedback.py")
    except SyntaxError as exc:
        return [*violations, f"chat_feedback.py syntax error: {exc}"]
    prop_fn = next(
        (
            n for n in ast.walk(cf_tree)
            if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef)) and n.name == "_apply_add_proposal"
        ),
        None,
    )
    if prop_fn is None:
        violations.append("chat_feedback.py: missing _apply_add_proposal")
    else:
        prop_src = ast.get_source_segment(chat_feedback_py, prop_fn) or ""
        if "is_structured_todo_decline_bucket" not in prop_src:
            violations.append("chat_feedback.py: _apply_add_proposal must scope direct todo landing via is_structured_todo_decline_bucket")

    try:
        conn_tree = ast.parse(connectors_py, filename="connectors.py")
    except SyntaxError as exc:
        return [*violations, f"connectors.py syntax error: {exc}"]
    digest_fn = _find_func_ast(conn_tree, "recent_connector_digest")
    if digest_fn is None:
        violations.append("connectors.py: missing recent_connector_digest")
    else:
        digest_src = ast.get_source_segment(connectors_py, digest_fn) or ""
        for required_key in ('"owner_participated"', '"mentions_self"', '"mentions_others_only"'):
            if required_key not in digest_src:
                violations.append(f"connectors.py: recent_connector_digest must expose {required_key}")
    return violations


def _find_watch_test_run_defaults_isolation_violations(
    watch_sources: dict[str, str],
    watch_composition_src: str,
) -> list[str]:
    """Ensure every Watch persisted preference is cleared on a new `MOMO_WATCH_TEST_RUN_ID`.

    Passes if WatchComposition.make() writes `momo.watch.lastTestRunID` inside its reset block AND either:
    - sweeps `dictionaryRepresentation()` keys with `.hasPrefix("momo.watch.")` via a non-literal
      `removeObject(forKey:)` while preserving `momo.watch.lastTestRunID` (and all declared keys match), or
    - explicitly calls `removeObject(forKey:)` for every declared Watch preference key.
    """
    sentinel = "momo.watch.lastTestRunID"
    declared_keys: dict[str, str] = {}
    violations: list[str] = []

    for rel_path, source in sorted(watch_sources.items()):
        code_only = _strip_swift_comments_and_strings(source)
        no_comments = _strip_c_style_comments(source)
        local_consts = {
            m.group(1): m.group(2)
            for m in re.finditer(r'\b(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?::\s*String)?\s*=\s*"([^"]+)"', no_comments)
        }

        for m in re.finditer(r"@AppStorage\s*\(", code_only):
            extracted = _extract_balanced_parens(code_only, m.end() - 1)
            if not extracted:
                continue
            _, close_idx = extracted
            raw_args = no_comments[m.end() : close_idx]
            key_scan = re.sub(r'\bwrappedValue\s*:\s*"[^"]*"', "", raw_args)
            key_match = re.search(r'"([^"]+)"', key_scan)
            if key_match:
                key = key_match.group(1)
            else:
                ident_match = re.search(r'(?:^|,)\s*(?:[A-Za-z_][A-Za-z0-9_]*\.)*([A-Za-z_][A-Za-z0-9_]*)\s*(?:,|$)', key_scan)
                if ident_match and ident_match.group(1) in local_consts:
                    key = local_consts[ident_match.group(1)]
                else:
                    violations.append(
                        f"{rel_path}: @AppStorage({raw_args.strip()}) uses a non-literal key that cannot be verified for MOMO_WATCH_TEST_RUN_ID reset"
                    )
                    continue
            if key != sentinel and key not in declared_keys:
                declared_keys[key] = rel_path

        for m in re.finditer(r"\.(?:set|setValue)\s*\(", code_only):
            extracted = _extract_balanced_parens(code_only, m.end() - 1)
            if not extracted:
                continue
            _, close_idx = extracted
            raw_args = no_comments[m.end() : close_idx]
            fk_lit = re.search(r'\bforKey\s*:\s*"(momo\.watch\.[^"]+)"', raw_args)
            if fk_lit:
                key = fk_lit.group(1)
            else:
                fk_id = re.search(r"\bforKey\s*:\s*(?:[A-Za-z_][A-Za-z0-9_]*\.)*([A-Za-z_][A-Za-z0-9_]*)\b", raw_args)
                key = local_consts.get(fk_id.group(1), "") if fk_id else ""
                if not key.startswith("momo.watch."):
                    continue
            if key != sentinel and key not in declared_keys:
                declared_keys[key] = rel_path

    comp_code = _strip_swift_comments_and_strings(watch_composition_src)
    comp_nocomm = _strip_c_style_comments(watch_composition_src)
    make_match = re.search(r"\bstatic\s+func\s+make\s*\(\s*\)[^{]*\{", comp_code)
    if not make_match:
        return [*violations, "Apps/WatchApp/Bootstrap/WatchComposition.swift: missing static func make()"]
    make_extracted = _extract_brace_block(comp_code, make_match.end() - 1)
    if not make_extracted:
        return [*violations, "Apps/WatchApp/Bootstrap/WatchComposition.swift: unterminated static func make()"]
    make_start = make_match.end() - 1
    _, make_end = make_extracted
    make_code = comp_code[make_start : make_end + 1]
    make_nocomm = comp_nocomm[make_start : make_end + 1]

    if not re.search(r'(?<!#)\b(?:if|guard)\b[\s\S]*?"MOMO_WATCH_TEST_RUN_ID"', make_nocomm):
        return [*violations, "Apps/WatchApp/Bootstrap/WatchComposition.swift: missing MOMO_WATCH_TEST_RUN_ID simulator test-isolation check in make()"]

    sentinel_idents = {
        m.group(1)
        for m in re.finditer(
            r'\b(?:let|var)\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?::\s*String)?\s*=\s*"momo\.watch\.lastTestRunID"',
            make_nocomm,
        )
    }
    sentinel_alts = [r'"momo\.watch\.lastTestRunID"'] + [rf"\b{re.escape(name)}\b" for name in sorted(sentinel_idents)]
    sentinel_pat = "(?:" + "|".join(sentinel_alts) + ")"

    reset_span: tuple[int, int] | None = None
    for if_m in re.finditer(r"(?<!#)\bif\b", make_code):
        idx = if_m.end()
        while idx < len(make_code):
            ch = make_code[idx]
            if ch == "(":
                bal = _extract_balanced_parens(make_code, idx)
                idx = bal[1] + 1 if bal else idx + 1
                continue
            if ch == "{":
                cond_text = make_nocomm[if_m.end() : idx]
                if re.search(sentinel_pat, cond_text):
                    body_ex = _extract_brace_block(make_code, idx)
                    if body_ex:
                        reset_span = (idx, body_ex[1] + 1)
                break
            idx += 1
        if reset_span is not None:
            break

    if reset_span is None:
        return [*violations, "Apps/WatchApp/Bootstrap/WatchComposition.swift: missing momo.watch.lastTestRunID reset guard inside make()"]

    reset_code = make_code[reset_span[0] : reset_span[1]]
    reset_nocomm = make_nocomm[reset_span[0] : reset_span[1]]

    sentinel_set_positions: list[int] = []
    for m in re.finditer(r"\.(?:set|setValue)\s*\(", reset_code):
        ex = _extract_balanced_parens(reset_code, m.end() - 1)
        if ex and re.search(rf"\bforKey\s*:\s*{sentinel_pat}", reset_nocomm[m.end() : ex[1]]):
            sentinel_set_positions.append(m.start())
    if not sentinel_set_positions:
        violations.append(
            "Apps/WatchApp/Bootstrap/WatchComposition.swift: reset block must persist momo.watch.lastTestRunID via set(..., forKey:)"
        )

    literal_removed_keys: set[str] = set()
    dynamic_remove_positions: list[int] = []
    for m in re.finditer(r"\bremoveObject\s*\(", reset_code):
        ex = _extract_balanced_parens(reset_code, m.end() - 1)
        if not ex:
            continue
        raw_arg = reset_nocomm[m.end() : ex[1]]
        lit_m = re.search(r'\bforKey\s*:\s*"([^"]+)"', raw_arg)
        if lit_m:
            literal_removed_keys.add(lit_m.group(1))
        elif re.search(r"\bforKey\s*:", raw_arg):
            dynamic_remove_positions.append(m.start())

    has_dynamic_prefix_sweep = bool(
        dynamic_remove_positions
        and re.search(r"\bdictionaryRepresentation\s*\(\s*\)", reset_code)
        and re.search(r'\.hasPrefix\s*\(\s*"momo\.watch\."\s*\)', reset_nocomm)
    )
    if has_dynamic_prefix_sweep:
        excludes_sentinel = bool(
            re.search(rf"!=\s*{sentinel_pat}|{sentinel_pat}\s*!=", reset_nocomm)
            or re.search(rf"(?:==\s*{sentinel_pat}|{sentinel_pat}\s*==)[\s\S]{{0,80}}\bcontinue\b", reset_nocomm)
        )
        sets_after_remove = bool(sentinel_set_positions and sentinel_set_positions[-1] > dynamic_remove_positions[-1])
        if not (excludes_sentinel or sets_after_remove):
            violations.append(
                "Apps/WatchApp/Bootstrap/WatchComposition.swift: momo.watch.* prefix sweep wipes "
                "momo.watch.lastTestRunID; exclude it or write it after removeObject(forKey:)"
            )
        for key, rel_path in sorted(declared_keys.items()):
            if not key.startswith("momo.watch.") and key not in literal_removed_keys:
                violations.append(
                    f"{rel_path}: Watch preference '{key}' lacks the 'momo.watch.' prefix and escapes the prefix sweep in WatchComposition.swift"
                )
        return violations

    for key, rel_path in sorted(declared_keys.items()):
        if key not in literal_removed_keys:
            violations.append(
                f"{rel_path}: Watch preference '{key}' is not cleared on new MOMO_WATCH_TEST_RUN_ID in "
                "Apps/WatchApp/Bootstrap/WatchComposition.swift (add removeObject(forKey:) or sweep momo.watch.* by prefix)"
            )
    return violations


def _find_watch_capture_observation_isolation_violations(
    watch_capture_view_src: str,
) -> list[str]:
    """Ensure CaptureView never observes 10 Hz `captureMeter.history` / `displayHistory` directly."""
    stripped = _strip_swift_comments_and_strings(watch_capture_view_src)
    violations: list[str] = []
    if re.search(r"\bcaptureMeter\s*\.\s*(?:history|displayHistory)\b", stripped):
        violations.append(
            "Apps/WatchApp/Features/Capture/CaptureView.swift must not read captureMeter.history or "
            "captureMeter.displayHistory directly (use coalesced isVoiceActive/hasSignal)"
        )
    return violations


def _find_mac_composer_attachment_violations(
    client_controls_src: str,
    composer_surface_src: str,
    chat_renderer_src: str,
    desktop_views_src: str,
    mac_app_src: str,
) -> list[str]:
    """Ensure macOS composer drag-and-drop & paste use AppKit overlay ahead of NSTextField/WKWebView."""
    controls = _strip_swift_comments_and_strings(client_controls_src)
    surface = _strip_swift_comments_and_strings(composer_surface_src)
    renderer = _strip_swift_comments_and_strings(chat_renderer_src)
    desktop = _strip_swift_comments_and_strings(desktop_views_src)
    mac_app = _strip_swift_comments_and_strings(mac_app_src)
    violations: list[str] = []
    if re.search(r"\.\s*onDrop\s*\(\s*of\s*:\s*\[\s*\.fileURL\s*\]", controls):
        violations.append(
            "ClientControls.swift must not regress to SwiftUI .onDrop(of: [.fileURL]) "
            "(swallowed by _SystemTextFieldFieldEditor and drops non-file images)"
        )
    if not re.search(r"\bMacComposerDropOverlay\s*\(", controls):
        violations.append("ClientControls.swift must mount MacComposerDropOverlay for standalone composer drops")
    if not re.search(r"\bonPaste\s*:", controls):
        violations.append("ClientControls.swift must wire onPaste: on ComposerReturnKeyHandler")
    if not re.search(r"\baddAttachmentsAsync\s*\(", controls):
        violations.append("ClientControls.swift must persist attachments off-MainActor via addAttachmentsAsync")
    if not re.search(r"\bMacComposerDropOverlay\s*\(", desktop):
        violations.append("DesktopViews.swift must mount MacComposerDropOverlay on the DesktopChat pane")
    if not re.search(r"\bNSFilePromiseReceiver\s*\.\s*readableDraggedTypes\b", surface):
        violations.append("ComposerSurface.swift must register NSFilePromiseReceiver.readableDraggedTypes")
    if not re.search(r"\boverride\s+func\s+hitTest\s*\(", surface):
        violations.append("ComposerSurface.swift drop overlay must override hitTest(_:) to pass clicks through")
    if not re.search(r"\bunregisterDraggedTypes\s*\(\s*\)", renderer):
        violations.append("ChatRendererView.swift must call unregisterDraggedTypes() on ChatWKWebView")
    if not re.search(r"\bperformPasteInKeyWindow\s*\(\s*\)", mac_app):
        violations.append("MoMoAgentMacApp.swift must route Edit -> Paste through MacComposerPasteRegistry.performPasteInKeyWindow()")
    return violations


def _extract_kotlin_when_string_cases(when_body: str) -> set[str]:
    """Extract top-level string-literal case labels preceding `->` inside a Kotlin `when (type) { ... }` block."""
    if when_body.startswith("{") and when_body.endswith("}"):
        when_body = when_body[1:-1]
    tokens: list[tuple[str, str]] = []
    depth = 0
    i = 0
    n = len(when_body)
    while i < n:
        ch = when_body[i]
        if ch in "\"'":
            nxt = _skip_c_string_or_char(when_body, i)
            if nxt != i:
                if depth == 0 and ch == '"':
                    raw = when_body[i:nxt]
                    val = raw[3:-3] if raw.startswith('"""') else raw[1:-1]
                    tokens.append(("STR", val))
                i = nxt
                continue
        if ch in "{([":
            depth += 1
            if depth == 1:
                tokens.append(("OTHER", ch))
        elif ch in "})]":
            depth = max(0, depth - 1)
        elif depth == 0:
            if when_body.startswith("->", i):
                tokens.append(("ARROW", "->"))
                i += 2
                continue
            if ch == ",":
                tokens.append(("COMMA", ","))
            elif not ch.isspace():
                j = i + 1
                while j < n and not when_body[j].isspace() and when_body[j] not in "\"'{([})]," and not when_body.startswith("->", j):
                    j += 1
                tokens.append(("OTHER", when_body[i:j]))
                i = j
                continue
        i += 1
    events: set[str] = set()
    for idx, (kind, _) in enumerate(tokens):
        if kind != "ARROW":
            continue
        k = idx - 1
        while k >= 0 and tokens[k][0] == "STR":
            label = tokens[k][1]
            if re.fullmatch(r"[A-Za-z][A-Za-z0-9_]*", label):
                events.add(label)
            if k >= 2 and tokens[k - 1][0] == "COMMA":
                k -= 2
            else:
                break
    return events


def _find_android_chat_bridge_feature_parity_violations(
    chat_js: str,
    android_bridge_js: str,
    android_chat_screen_kt: str,
) -> list[str]:
    """Enforce bidirectional WebView emitter <-> Android consumer parity across chat.js, android-bridge.js, and ChatScreen.kt."""
    violations: list[str] = []
    cleaned_kt = _strip_c_comments(android_chat_screen_kt)
    anchor_events = {"readingPosition", "copy", "link", "retryMessage", "messageFeedback", "choiceDecision", "replyToMessage"}
    handled_events: set[str] | None = None
    first_cases: set[str] | None = None
    for when_match in re.finditer(r"\bwhen\s*\(\s*type\s*\)\s*\{", cleaned_kt):
        when_block = _extract_brace_block(cleaned_kt, when_match.end() - 1)
        if not when_block:
            continue
        cases = _extract_kotlin_when_string_cases(when_block[0])
        if first_cases is None:
            first_cases = cases
        if cases & anchor_events:
            handled_events = cases
            break
    if handled_events is None:
        handled_events = first_cases
    if handled_events is None:
        return ["ChatScreen.kt: missing `when (type)` WebView bridge dispatcher"]

    ignored_events, _ = _extract_js_ignored_events(android_bridge_js)
    for event_name in sorted(handled_events & ignored_events):
        violations.append(
            f"android-bridge.js drops '{event_name}' in IGNORED_EVENTS even though Android ChatScreen.kt handles it"
        )

    cleaned_js = _strip_js_comments(chat_js)
    fn_bodies: dict[str, str] = {}
    for fn_name in ("isActionTriggerEligiblePart", "openReactionPopoverFor"):
        fn_match = re.search(rf"\bfunction\s+{fn_name}\s*\([^)]*\)\s*\{{", cleaned_js)
        fn_block = _extract_brace_block(cleaned_js, fn_match.end() - 1) if fn_match else None
        if not fn_block:
            violations.append(f"chat.js: missing `function {fn_name}(...)`")
            return violations
        fn_bodies[fn_name] = fn_block[0]

    # Scope `!isAndroidPlatform()` checks to the reply-eligibility statement itself to avoid false positives
    # from unrelated platform conditionals elsewhere in openReactionPopoverFor.
    trigger_body = fn_bodies["isActionTriggerEligiblePart"]
    trigger_tail = trigger_body.split("chatFeedbackSupported", 1)[-1]
    trigger_excludes_android = bool(
        re.search(r"!\s*isAndroidPlatform\s*\(\s*\)|if\s*\(\s*isAndroidPlatform\s*\(\s*\)\s*\)\s*return\s+false", trigger_tail)
    )
    can_show_m = re.search(r"\b(?:const|let|var)\s+canShowReply\s*=([^;]+);", fn_bodies["openReactionPopoverFor"])
    if not can_show_m:
        violations.append("chat.js:openReactionPopoverFor: missing `canShowReply` declaration")
        return violations
    popover_excludes_android = bool(re.search(r"!\s*isAndroidPlatform\s*\(\s*\)", can_show_m.group(1)))

    android_handles_reply = "replyToMessage" in handled_events
    for fn_name, excludes_android, label in (
        ("isActionTriggerEligiblePart", trigger_excludes_android, "reply trigger"),
        ("openReactionPopoverFor", popover_excludes_android, "`canShowReply` / `popoverReply`"),
    ):
        if android_handles_reply and excludes_android:
            violations.append(
                f"chat.js:{fn_name} still gates {label} behind `!isAndroidPlatform()` "
                "even though Android ChatScreen.kt handles 'replyToMessage'"
            )
        elif not android_handles_reply and not excludes_android:
            violations.append(
                f"chat.js:{fn_name} exposes {label} on Android without a 'replyToMessage' handler in ChatScreen.kt"
            )

    return violations


_SHUTDOWN_MUT_OPS = frozenset({"add", "discard", "remove", "append", "pop", "clear", "update"})


def _find_gateway_shutdown_hygiene_violations(
    gateway_src: str,
    agy_gateway_src: str,
) -> list[str]:
    """Verify gateway on_cleanup cancels every tracked task/task-set, sets every stop Event/dict,
    and shares one lock + pre-call `_stopping` ordering for any collection shared with asyncio.to_thread workers."""
    violations: list[str] = []

    def _self_attr(node: ast.AST, attr: str | None = None) -> str | None:
        if (
            isinstance(node, ast.Attribute)
            and isinstance(node.value, ast.Name)
            and node.value.id == "self"
            and (attr is None or node.attr == attr)
        ):
            return node.attr
        return None

    def _expr_uses_attr_or_var(node: ast.AST, target_attr: str, derived: set[str]) -> bool:
        return any(
            _self_attr(n, target_attr) is not None or (isinstance(n, ast.Name) and n.id in derived)
            for n in ast.walk(node)
        )

    def _method_invokes_on_self_attr(fn: ast.AST, target_attr: str, method_name: str) -> bool:
        derived: set[str] = set()
        changed = True
        while changed:
            changed = False
            for n in ast.walk(fn):
                if isinstance(n, ast.Assign) and _expr_uses_attr_or_var(n.value, target_attr, derived):
                    for tgt in n.targets:
                        for name in _extract_assigned_names(tgt):
                            if name not in derived:
                                derived.add(name)
                                changed = True
                elif isinstance(n, ast.For) and _expr_uses_attr_or_var(n.iter, target_attr, derived):
                    for name in _extract_assigned_names(n.target):
                        if name not in derived:
                            derived.add(name)
                            changed = True
        for n in ast.walk(fn):
            if isinstance(n, ast.Call) and isinstance(n.func, ast.Attribute) and n.func.attr == method_name:
                recv = n.func.value
                if _self_attr(recv, target_attr) is not None or (isinstance(recv, ast.Name) and recv.id in derived):
                    return True
        return False

    def _analyze_method_locks(fn: ast.AST, param_names: set[str]) -> dict[str, object]:
        mut_locks: dict[str, list[frozenset[str]]] = {}
        read_locks: dict[str, list[tuple[int, frozenset[str]]]] = {}
        stopping_guards: list[tuple[int, frozenset[str]]] = []
        stopping_sets: list[tuple[int, frozenset[str]]] = []
        param_call_lines: list[int] = []

        def visit(node: ast.AST, locks: frozenset[str]) -> None:
            if isinstance(node, (ast.With, ast.AsyncWith)):
                added = frozenset(
                    name
                    for item in node.items
                    if (name := _self_attr(item.context_expr)) is not None
                )
                for item in node.items:
                    visit(item.context_expr, locks)
                next_locks = locks | added
                for stmt in node.body:
                    visit(stmt, next_locks)
                return
            if isinstance(node, ast.If):
                if any(_self_attr(n, "_stopping") is not None for n in ast.walk(node.test)) and any(
                    isinstance(n, (ast.Return, ast.Raise)) for n in ast.walk(ast.Module(body=node.body, type_ignores=[]))
                ):
                    stopping_guards.append((node.lineno, locks))
            elif isinstance(node, ast.Assign):
                if (
                    isinstance(node.value, ast.Constant)
                    and node.value.value is True
                    and any(_self_attr(t, "_stopping") is not None for t in node.targets)
                ):
                    stopping_sets.append((node.lineno, locks))
            elif isinstance(node, ast.Call):
                if isinstance(node.func, ast.Name) and node.func.id in param_names:
                    param_call_lines.append(node.lineno)
                if isinstance(node.func, ast.Attribute) and node.func.attr in _SHUTDOWN_MUT_OPS:
                    col = _self_attr(node.func.value)
                    if col:
                        mut_locks.setdefault(col, []).append(locks)
                        for arg in node.args:
                            visit(arg, locks)
                        for kw in node.keywords:
                            visit(kw.value, locks)
                        return
            attr = _self_attr(node)
            if attr and isinstance(getattr(node, "ctx", None), ast.Load):
                read_locks.setdefault(attr, []).append((node.lineno, locks))
                return
            for child in ast.iter_child_nodes(node):
                visit(child, locks)

        visit(fn, frozenset())
        return {
            "mut_locks": mut_locks,
            "read_locks": read_locks,
            "stopping_guards": stopping_guards,
            "stopping_sets": stopping_sets,
            "param_call_lines": param_call_lines,
        }

    for rel_name, src, class_name in (
        ("superagent_gateway.py", gateway_src, "SuperAgentGateway"),
        ("backends/agy/gateway.py", agy_gateway_src, "AgyGateway"),
    ):
        try:
            tree = ast.parse(src, filename=rel_name)
        except SyntaxError as exc:
            violations.append(f"{rel_name}: syntax error while checking shutdown hygiene ({exc})")
            continue
        cls = _find_class_ast(tree, class_name)
        if cls is None:
            violations.append(f"{rel_name}: missing class {class_name}")
            continue
        methods = {
            n.name: n
            for n in cls.body
            if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef))
        }
        if "on_cleanup" not in methods:
            violations.append(f"{rel_name}:{class_name}: missing on_cleanup method")
            continue

        # Transitive closure of self.<helper>() methods reachable from on_cleanup.
        cleanup_nodes: list[ast.FunctionDef | ast.AsyncFunctionDef] = []
        seen_methods: set[str] = set()
        queue = ["on_cleanup"]
        while queue:
            mname = queue.pop()
            if mname in seen_methods or mname not in methods:
                continue
            seen_methods.add(mname)
            mnode = methods[mname]
            cleanup_nodes.append(mnode)
            for n in ast.walk(mnode):
                if isinstance(n, ast.Call):
                    callee = _self_attr(n.func)
                    if callee in methods and callee not in seen_methods:
                        queue.append(callee)

        # Single pass over class AST: discover tracked tasks/task-sets, stop events/dicts, and to_thread helpers.
        task_attrs: set[str] = set()
        stop_attrs: set[str] = set()
        to_thread_helpers: set[str] = set()
        for node in ast.walk(cls):
            if isinstance(node, ast.AnnAssign):
                attr = _self_attr(node.target)
                ann_src = ast.unparse(node.annotation) if node.annotation is not None else ""
                if attr and "Task" in ann_src and (
                    attr.endswith(("_task", "_tasks")) or attr in {"_tasks", "_reading_cover_backfill_draining"}
                ):
                    task_attrs.add(attr)
                if attr and "Event" in ann_src and attr.endswith(("_stop", "_stops")):
                    stop_attrs.add(attr)
            elif isinstance(node, ast.Assign):
                call_attr = (
                    node.value.func.attr
                    if isinstance(node.value, ast.Call) and isinstance(node.value.func, ast.Attribute)
                    else None
                )
                for tgt in node.targets:
                    attr = _self_attr(tgt)
                    if not attr:
                        continue
                    if call_attr == "create_task" and attr.endswith("_task"):
                        task_attrs.add(attr)
                    elif call_attr == "Event" and attr.endswith(("_stop", "_stops")):
                        stop_attrs.add(attr)
            elif (
                isinstance(node, ast.Call)
                and isinstance(node.func, ast.Attribute)
                and node.func.attr == "to_thread"
                and node.args
            ):
                target_name = _self_attr(node.args[0])
                if target_name in methods:
                    to_thread_helpers.add(target_name)

        for attr in sorted(task_attrs):
            if not any(_method_invokes_on_self_attr(m, attr, "cancel") for m in cleanup_nodes):
                violations.append(
                    f"{rel_name}:{class_name}: tracked task `self.{attr}` is never cancelled in on_cleanup"
                )
        for attr in sorted(stop_attrs):
            if not any(_method_invokes_on_self_attr(m, attr, "set") for m in cleanup_nodes):
                violations.append(
                    f"{rel_name}:{class_name}: stop event `self.{attr}` is never `.set()` in on_cleanup"
                )

        # Shared cross-thread collections between asyncio.to_thread(self.<helper>, ...) and on_cleanup.
        cleanup_analyses = {m.name: _analyze_method_locks(m, set()) for m in cleanup_nodes}
        for helper_name in sorted(to_thread_helpers):
            helper_node = methods[helper_name]
            param_names = {a.arg for a in helper_node.args.args[1:]}
            h_info = _analyze_method_locks(helper_node, param_names)
            mut_locks_map: dict[str, list[frozenset[str]]] = h_info["mut_locks"]  # type: ignore[assignment]
            param_call_lines: list[int] = h_info["param_call_lines"]  # type: ignore[assignment]
            stopping_guards: list[tuple[int, frozenset[str]]] = h_info["stopping_guards"]  # type: ignore[assignment]
            for col_attr, h_lock_sets in sorted(mut_locks_map.items()):
                readers = [
                    (cname, analysis["read_locks"][col_attr], analysis["stopping_sets"])  # type: ignore[index]
                    for cname, analysis in cleanup_analyses.items()
                    if col_attr in analysis["read_locks"]  # type: ignore[operator]
                ]
                if not readers:
                    continue
                if any(not ls for ls in h_lock_sets):
                    violations.append(
                        f"{rel_name}:{class_name}.{helper_name}: mutates `self.{col_attr}` from a to_thread worker "
                        "without holding a `with self.<lock>:` guard (races on_cleanup)"
                    )
                common_locks = set.intersection(*(set(ls) for ls in h_lock_sets)) if all(h_lock_sets) else set()
                for cname, c_reads, c_stopping_sets in readers:
                    if any(not ls for _, ls in c_reads):
                        violations.append(
                            f"{rel_name}:{class_name}.{cname}: reads `self.{col_attr}` without holding "
                            "`with self.<lock>:` while to_thread workers mutate it"
                        )
                    elif common_locks:
                        c_common = set.intersection(*(set(ls) for _, ls in c_reads))
                        shared = common_locks & c_common
                        if not shared:
                            violations.append(
                                f"{rel_name}:{class_name}.{cname}: locks a different lock than `{helper_name}` "
                                f"when accessing shared `self.{col_attr}`"
                            )
                        else:
                            first_read_line = min(ln for ln, _ in c_reads)
                            has_locked_stop_before = any(
                                ln <= first_read_line and bool(ls & shared) for ln, ls in c_stopping_sets
                            )
                            if not has_locked_stop_before:
                                violations.append(
                                    f"{rel_name}:{class_name}.{cname}: must set `self._stopping = True` under the "
                                    f"shared lock before reading `self.{col_attr}` (prevents TOCTOU race)"
                                )
                        common_locks &= c_common
                if param_call_lines:
                    first_call_line = min(param_call_lines)
                    guard_ok = any(
                        ln < first_call_line and (bool(ls & common_locks) if common_locks else bool(ls))
                        for ln, ls in stopping_guards
                    )
                    if not guard_ok:
                        violations.append(
                            f"{rel_name}:{class_name}.{helper_name}: to_thread wrapper sharing `self.{col_attr}` with "
                            "on_cleanup must check `self._stopping` and return/raise inside the shared lock before invoking the target callable"
                        )

    return violations


def _find_voiceprint_async_rematch_and_per_source_txn_violations(
    context_store_py: str,
    voiceprint_store_py: str,
    context_server_py: str,
    desktop_model_swift: str,
    desktop_audio_player_swift: str,
    desktop_voiceprints_swift: str,
    iphone_speaker_menu_swift: str,
    iphone_speaker_profiles_swift: str,
) -> list[str]:
    """Guard against blocking Mac/iPhone speaker tagging on synchronous full-DB voiceprint rematch
    and against holding a single SQLite write transaction across multi-recording speaker refreshes."""
    violations: list[str] = []

    def _is_write_with(node: ast.AST) -> bool:
        return isinstance(node, ast.With) and any(
            isinstance(call, ast.Call)
            and isinstance(call.func, ast.Attribute)
            and call.func.attr == "write"
            for item in node.items
            for call in ast.walk(item.context_expr)
        )

    def _check_per_source_txn(rel_path: str, src: str, class_name: str, fn_name: str, loop_vars: set[str]) -> None:
        fn_src = _extract_python_function(src, fn_name, class_name=class_name)
        if not fn_src:
            violations.append(f"{rel_path}: missing {class_name}.{fn_name}")
            return
        try:
            fn_node = ast.parse(textwrap.dedent(fn_src)).body[0]
        except SyntaxError:
            violations.append(f"{rel_path}: failed to parse {fn_name}")
            return
        loop_with_write = False
        outer_write_wrapping_loop = False
        for node in ast.walk(fn_node):
            if _is_write_with(node) and any(
                isinstance(child, ast.For)
                and isinstance(child.target, ast.Name)
                and child.target.id in loop_vars
                for child in ast.walk(node)
            ):
                outer_write_wrapping_loop = True
            if (
                isinstance(node, ast.For)
                and isinstance(node.target, ast.Name)
                and node.target.id in loop_vars
                and any(_is_write_with(child) for child in ast.walk(node))
            ):
                loop_with_write = True
        if outer_write_wrapping_loop or not loop_with_write:
            violations.append(
                f"{rel_path}: {fn_name} must open a short per-source write() transaction inside its per-source loop (never one monolithic transaction across recordings)"
            )

    _check_per_source_txn("context_store.py", context_store_py, "ContextStore", "refresh_mac_source_speakers", {"source_id"})
    _check_per_source_txn("voiceprint_store.py", voiceprint_store_py, "VoiceprintStore", "rematch_history", {"src_id", "source_id"})

    init_fn = _extract_python_function(context_server_py, "__init__", class_name="ContextService")
    if not init_fn or "_voiceprint_rematch_lock" not in init_fn:
        violations.append(
            "context_server.py: ContextService.__init__ must eagerly initialize _voiceprint_rematch_lock (avoid lazy lock creation race)"
        )

    # Every interactive Mac/iPhone speaker bind or guest claim call site must pass `asyncRematch:` (and never hardcoded `false`).
    swift_call_checks = [
        ("Apps/MacApp/Desktop/DesktopModel.swift", desktop_model_swift, "bindTranscriptSpeaker"),
        ("Apps/MacApp/Desktop/DesktopModel.swift", desktop_model_swift, "claimUnclaimedGuest"),
        ("Apps/MacApp/Desktop/DesktopAudioPlayer.swift", desktop_audio_player_swift, "bindTranscriptSpeaker"),
        ("Apps/MacApp/Desktop/DesktopVoiceprints.swift", desktop_voiceprints_swift, "claimUnclaimedGuest"),
        ("Apps/iPhoneApp/Features/RecordingDetail/SpeakerFeedbackMenu.swift", iphone_speaker_menu_swift, "bindTranscriptSpeaker"),
        ("Apps/iPhoneApp/Features/Settings/SpeakerProfilesView.swift", iphone_speaker_profiles_swift, "claimUnclaimedGuest"),
    ]
    for rel_path, src, method in swift_call_checks:
        cleaned = _strip_swift_comments_and_strings(src)
        pattern = re.compile(rf"(?<![\w$]){re.escape(method)}\s*\(")
        found_call = False
        for match in pattern.finditer(cleaned):
            if re.search(r"\bfunc\s+$", cleaned[: match.start()]):
                continue
            found_call = True
            depth, idx = 1, match.end()
            while idx < len(cleaned) and depth > 0:
                depth += 1 if cleaned[idx] == "(" else (-1 if cleaned[idx] == ")" else 0)
                idx += 1
            call_args = cleaned[match.end() : idx - 1]
            if not re.search(r"\basyncRematch\s*:", call_args) or re.search(r"\basyncRematch\s*:\s*false\b", call_args):
                violations.append(
                    f"{rel_path}: call to {method}(...) must pass non-false asyncRematch: to avoid blocking UI on synchronous full-DB voiceprint rematch"
                )
        if not found_call:
            violations.append(f"{rel_path}: expected call site to {method}(...)")

    def _strip_task_blocks(swift_body: str) -> str:
        out: list[str] = []
        pos = 0
        for m in re.finditer(r"\bTask(?:\.detached)?\s*(?:\([^)]*\))?\s*\{", swift_body):
            if m.start() < pos:
                continue
            out.append(swift_body[pos : m.start()])
            depth, idx = 1, m.end()
            while idx < len(swift_body) and depth > 0:
                depth += 1 if swift_body[idx] == "{" else (-1 if swift_body[idx] == "}" else 0)
                idx += 1
            pos = idx
        out.append(swift_body[pos:])
        return "".join(out)

    # DesktopModel speaker mutations must not synchronously block popover/sheet dismissal on inline await loadContext(...).
    for fn_name in ("bindTranscriptSpeaker", "claimUnclaimedGuest", "rejectSpeakerMatch"):
        matched_fns = [body for name, _, body in _extract_swift_functions(desktop_model_swift) if name == fn_name]
        if not matched_fns:
            violations.append(f"Apps/MacApp/Desktop/DesktopModel.swift: missing func {fn_name}")
        else:
            outside_task = _strip_task_blocks(_strip_swift_comments_and_strings(matched_fns[0]))
            if re.search(r"\bawait\s+(?:self\??\.)?loadContext\s*\(", outside_task):
                violations.append(
                    f"Apps/MacApp/Desktop/DesktopModel.swift: {fn_name} must trigger loadContext asynchronously instead of blocking caller with inline `await loadContext(...)`"
                )

    return violations


def _find_direct_capture_safety_violations(
    earphone_route_swift: str,
    earphone_runtime_swift: str,
    control_inbox_swift: str,
    capture_lease_swift: str,
    recording_status_swift: str,
    phone_runtime_swift: str,
) -> list[str]:
    violations: list[str] = []
    route_code = _strip_swift_comments_and_strings(earphone_route_swift)
    runtime_code = _strip_swift_comments_and_strings(earphone_runtime_swift)
    inbox_code = _strip_swift_comments_and_strings(control_inbox_swift)
    lease_code = _strip_swift_comments_and_strings(capture_lease_swift)
    recording_status_code = _strip_swift_comments_and_strings(recording_status_swift)
    phone_runtime_code = _strip_swift_comments_and_strings(phone_runtime_swift)

    if not (
        "gate.interruptionBegan()" in route_code
        and "gate.interruptionEnded(" in route_code
        and "gate.mediaServicesReset()" in route_code
    ):
        violations.append(
            "EarphoneAudioRoute.swift must commit interruptionBegan, interruptionEnded, and mediaServicesReset synchronously on EarphoneInputGate"
        )

    spool_pos = runtime_code.find("CaptureSpool.recover(")
    interrupted_pos = runtime_code.find("store.recoverInterruptedEpochs()")
    if not (spool_pos != -1 and interrupted_pos != -1 and spool_pos < interrupted_pos):
        violations.append(
            "EarphoneCaptureRuntime.prepare() must run CaptureSpool.recover before store.recoverInterruptedEpochs()"
        )

    if ".stopCapture" in inbox_code:
        violations.append(
            "ControlInbox.swift must not retain legacy .stopCapture command-queue routing after CaptureLease clean cut"
        )

    if "writer == .watch" not in lease_code or "func supersedes(" not in lease_code:
        violations.append(
            "CaptureLease.swift must define strict total-order supersedes(_:) with deterministic .watch tie-break"
        )

    cold_idx = recording_status_code.find("func coldStatus(")
    cold_body = recording_status_code[cold_idx : cold_idx + 800] if cold_idx != -1 else ""
    if "captureLease:" not in cold_body:
        violations.append(
            "RecordingStore.coldStatus() must carry persisted captureLease into WatchCaptureStatus"
        )

    select_idx = runtime_code.find("func select(")
    select_body = runtime_code[select_idx : select_idx + 1800] if select_idx != -1 else ""
    mbb_pos = select_body.find("makeBeforeBreakStartPhone(")
    commit_pos = select_body.find("commitPhoneCaptureClaim()")
    if not (mbb_pos != -1 and commit_pos != -1 and mbb_pos < commit_pos):
        violations.append(
            "EarphoneCaptureRuntime.select(.phone) must complete makeBeforeBreakStartPhone before commitPhoneCaptureClaim()"
        )

    wait_pos = phone_runtime_code.find("waitForInitialWatchContext(")
    fg_earphone_pos = phone_runtime_code.find("await earphone?.foreground()")
    if not (wait_pos != -1 and fg_earphone_pos != -1 and wait_pos < fg_earphone_pos):
        violations.append(
            "PhoneRuntime.foreground() must await receiver.waitForInitialWatchContext before earphone?.foreground()"
        )

    return violations


def _yaml_target_section(yml_text: str, target_name: str) -> str:
    m_targets = re.search(r"^targets:\n([\s\S]*?)(?=^\S|\Z)", yml_text, re.M)
    if not m_targets:
        return ""
    m = re.search(rf"^  {re.escape(target_name)}:\n([\s\S]*?)(?=^  [A-Za-z0-9_]+:\n|\Z)", m_targets.group(1), re.M)
    return m.group(1) if m else ""


def _pbx_target_block(pbx_text: str, target_name: str) -> str:
    m = re.search(rf"/\* {re.escape(target_name)} \*/ = \{{\s*isa = PBXNativeTarget;", pbx_text)
    if not m:
        return ""
    extracted = _extract_brace_block(pbx_text, pbx_text.index("{", m.start()))
    return extracted[0] if extracted else ""


def _pbx_resources_phase(pbx_text: str, target_name: str) -> str:
    m_res = re.search(r"\b([0-9A-Fa-f]{24})\s*/\*\s*Resources\s*\*/", _pbx_target_block(pbx_text, target_name))
    m_phase = re.search(rf"\b{m_res.group(1)}\s*/\*\s*Resources\s*\*/\s*=\s*\{{", pbx_text) if m_res else None
    extracted = _extract_brace_block(pbx_text, m_phase.end() - 1) if m_phase else None
    return extracted[0] if extracted else ""


def _find_custom_notification_sound_violations(
    notify_caf: Path,
    project_yml: str,
    pbxproj: str,
    desktop_notifications_swift: str,
    py_push_gw: str,
    cf_push_gw: str,
) -> list[str]:
    violations: list[str] = []
    caf_ok = False
    if notify_caf.is_file():
        size = notify_caf.stat().st_size
        if 0 < size <= 512 * 1024:
            with notify_caf.open("rb") as fh:
                caf_ok = fh.read(4) == b"caff"
    if not caf_ok:
        violations.append(
            "Apps/iPhoneApp/Resources/momo_notify.caf must exist as a valid Core Audio (.caf) file (<= 512 KB)"
        )

    ios_yml = _yaml_target_section(project_yml, "MoMoAgent")
    mac_yml = _yaml_target_section(project_yml, "MoMoAgentMac")
    if not (
        re.search(r"^\s*-\s+(?:path:\s+)?Apps/iPhoneApp\s*$", ios_yml, re.M)
        and "momo_notify.caf" not in ios_yml
        and re.search(r"^\s*-\s+(?:path:\s+)?Apps/iPhoneApp/Resources/momo_notify\.caf\s*$", mac_yml, re.M)
        and "momo_notify.caf in Resources" in _pbx_resources_phase(pbxproj, "MoMoAgent")
        and "momo_notify.caf in Resources" in _pbx_resources_phase(pbxproj, "MoMoAgentMac")
    ):
        violations.append(
            "project.yml & project.pbxproj: momo_notify.caf must be bundled in both MoMoAgent (iOS) and MoMoAgentMac (macOS) Resources"
        )

    for watch_target in ("MoMoAgentWatch", "MoMoAgentWatchWidget"):
        yml_sec = _yaml_target_section(project_yml, watch_target)
        res_phase = _pbx_resources_phase(pbxproj, watch_target)
        if not (
            bool(yml_sec)
            and bool(res_phase)
            and "momo_notify.caf" not in yml_sec
            and "momo_notify.caf" not in res_phase
        ):
            violations.append(
                f"project.yml & project.pbxproj: {watch_target} must NOT bundle momo_notify.caf (UNNotificationSound(named:) is unavailable on watchOS)"
            )

    swift_ok = (
        bool(
            re.search(
                r'^\s*(?:(?:private|fileprivate|internal|public)\s+)?static\s+let\s+notificationSoundFilename(?:\s*:\s*String)?\s*=\s*"momo_notify\.caf"\s*(?://.*)?$',
                desktop_notifications_swift,
                re.M,
            )
        )
        and _has_swift_call_site(desktop_notifications_swift, "resolveNotificationSound")
    )

    py_ok = False
    try:
        py_tree = ast.parse(py_push_gw)
    except SyntaxError:
        violations.append("Services/NotificationGateway/gateway.py: failed to parse Python AST")
        py_tree = None
    if py_tree is not None:
        py_sound_val: object = None
        for stmt in py_tree.body:
            if isinstance(stmt, ast.Assign) and any(
                isinstance(t, ast.Name) and t.id == "NOTIFICATION_SOUND" for t in stmt.targets
            ):
                py_sound_val = stmt.value.value if isinstance(stmt.value, ast.Constant) else None
            elif (
                isinstance(stmt, ast.AnnAssign)
                and isinstance(stmt.target, ast.Name)
                and stmt.target.id == "NOTIFICATION_SOUND"
            ):
                py_sound_val = stmt.value.value if isinstance(stmt.value, ast.Constant) else None
        send_fn = _find_func_ast(py_tree, "send", class_name="APNs")
        has_py_sound_wire = send_fn is not None and any(
            isinstance(node, ast.Dict)
            and any(
                isinstance(k, ast.Constant)
                and k.value == "sound"
                and isinstance(v, ast.Name)
                and v.id == "NOTIFICATION_SOUND"
                for k, v in zip(node.keys, node.values)
            )
            for node in ast.walk(send_fn)
        )
        py_ok = py_sound_val == "momo_notify.caf" and has_py_sound_wire

    cf_clean = _strip_js_comments(cf_push_gw)
    cf_ok = bool(
        re.search(r"""\bconst\s+NOTIFICATION_SOUND\s*=\s*(['"])momo_notify\.caf\1""", cf_clean)
        and re.search(r"""(?:['"]sound['"]|\bsound)\s*:\s*NOTIFICATION_SOUND\b""", cf_clean)
    )

    if not (swift_ok and (py_tree is None or py_ok) and cf_ok):
        violations.append(
            "Custom notification sound filename (momo_notify.caf) must stay aligned across DesktopNotifications.swift, Services/NotificationGateway/gateway.py, and Services/NotificationGateway/cloudflare/worker.js"
        )

    return violations


_LOCAL_ONLY_CLIENT_ROUTES: frozenset[tuple[str, str]] = frozenset({
    # Desktop-only Mac local ZIP export (`DesktopModelConnection.swift`); never exposed over remote proxy.
    ("POST", "/momo/v1/diagnostics/export"),
})
_SWIFT_HTTP_CALL_RE = re.compile(
    r"\b(decode|request|rawRequest|rawDecode|post|postJSON|makeRequest|authorizedURLRequest|readSpeechState)\s*\("
)
_HTTP_VERB_RE = re.compile(r'"(GET|POST|PATCH|DELETE|HEAD|PUT)"')


def _normalize_client_route(sample_path: str) -> str | None:
    if sample_path.startswith("/pair/"):
        return None
    if sample_path == "/momo/v1/conversation/subscribe":
        return "/momo/v1/conversation/subscribe?after=0&domains=1"
    if re.fullmatch(r"/api/sessions/[^/]+/messages", sample_path):
        return f"{sample_path}?limit=100&offset=0&order=latest"
    return sample_path


def _extract_swift_client_routes(swift_client_sources: dict[str, str]) -> list[tuple[str, str, str]]:
    """Extract `(method, sample_path, source_loc)` for remote client routes in `MoMoAgentClient`."""
    extracted: list[tuple[str, str, str]] = []
    for rel_name, raw_src in sorted(swift_client_sources.items()):
        clean = _strip_c_style_comments(raw_src)
        todo_actions = sorted(set(re.findall(r'\btodoAction\(\s*"([^"]+)"', clean)))
        desktop_ops: list[str] = []
        m_ops = re.search(r"guard\s+\[([^\]]+)\]\.contains\(\s*operation\s*\)", clean)
        if m_ops:
            desktop_ops = re.findall(r'"([^"]+)"', m_ops.group(1))

        for m_call in _SWIFT_HTTP_CALL_RE.finditer(clean):
            callee = m_call.group(1)
            paren = _extract_balanced_parens(clean, m_call.end() - 1)
            if paren is None:
                continue
            call_args = paren[0]
            m_path = re.search(r"\bpath:\s*\[([^\]]+)\]", call_args)
            if not m_path:
                continue
            raw_list = m_path.group(1).strip()
            if raw_list == "String":
                continue
            elems = [e.strip() for e in raw_list.split(",") if e.strip()]
            if any(":" in e and "?" not in e for e in elems):
                continue

            m_meth = re.search(r"\bmethod:\s*([^,\n)]+)", call_args)
            if m_meth:
                methods = _HTTP_VERB_RE.findall(m_meth.group(1)) or ["GET"]
            elif callee in ("post", "postJSON"):
                methods = ["POST"]
            else:
                methods = ["GET"]

            variants: list[list[str]] = [[]]
            for elem in elems:
                if len(elem) >= 2 and elem[0] == '"' and elem[-1] == '"':
                    variants = [v + [elem[1:-1]] for v in variants]
                elif "?" in elem and ":" in elem:
                    lits = re.findall(r'"([^"]+)"', elem)
                    variants = [v + [lit] for v in variants for lit in (lits or ["sample-id-1"])]
                elif elem == "action" and todo_actions:
                    variants = [v + [act] for v in variants for act in todo_actions]
                elif elem == "operation" and desktop_ops:
                    variants = [v + [op] for v in variants for op in desktop_ops]
                elif "sha" in elem.lower() or "hash" in elem.lower():
                    variants = [v + ["a" * 64] for v in variants]
                elif any(v and v[-1] == "image" for v in variants):
                    variants = [v + ["a" * 32 + ".jpg"] for v in variants]
                else:
                    variants = [v + ["sample-id-1"] for v in variants]

            lineno = clean.count("\n", 0, m_call.start()) + 1
            for segs in variants:
                if not segs:
                    continue
                if segs[0] == "v1" and (len(segs) < 2 or segs[1] not in ("capabilities", "runs")):
                    segs = ["context"] + segs
                norm = _normalize_client_route("/" + "/".join(segs))
                if norm is not None:
                    for method in methods:
                        extracted.append((method, norm, f"{rel_name}:{lineno}"))
    return extracted


def _extract_android_client_routes(android_api_src: str) -> list[tuple[str, str, str]]:
    """Extract `(method, sample_path, source_loc)` for remote routes in Android `AgentApi.kt`."""
    clean = _strip_c_style_comments(android_api_src)
    extracted: list[tuple[str, str, str]] = []
    fun_starts = [m.start() for m in re.finditer(r"^\s*(?:(?:private|internal|public|suspend|inline)\s+)*fun\b", clean, re.M)]
    fun_starts.append(len(clean))
    route_re = re.compile(r'"((?:momo/v1|v1|desktop/v[12])/[^"?\n]+)')

    for idx in range(len(fun_starts) - 1):
        f_start, f_end = fun_starts[idx], fun_starts[idx + 1]
        fn_body = clean[f_start:f_end]
        methods = list(dict.fromkeys(
            (["POST"] if re.search(r"\bpostOperation\s*\(", fn_body) else [])
            + re.findall(r'\bmethod\s*=\s*"(GET|POST|PATCH|DELETE|HEAD|PUT)"', fn_body)
            + re.findall(r'\b(?:executeJson|executeIgnoringBody|executeProbe|executeBytes|openSse)\s*(?:<[^>]*>)?\s*\(\s*"(GET|POST|PATCH|DELETE|HEAD|PUT)"', fn_body)
        ))
        if not methods:
            continue
        is_ctx = "dataURL" in fn_body or "contextBase" in fn_body
        for m_route in route_re.finditer(fn_body):
            raw_path = m_route.group(1)
            candidates = [raw_path]
            if "$suffix" in raw_path and "approval" in fn_body:
                candidates = [raw_path.replace("$suffix", s) for s in ("approval", "clarify")]
            elif "$operation" in raw_path:
                candidates = [raw_path.replace("$operation", s) for s in ("request", "claim", "release", "heartbeat")]
            lineno = clean.count("\n", 0, f_start + m_route.start()) + 1
            for cand in candidates:
                cand = re.sub(r"\$(?:query|suffix)\b", "", cand)
                cand = re.sub(r"\$\{encodeSegment\([^)]*sha[^)]*\)\}|\$sha256", "a" * 64, cand, flags=re.I)
                cand = re.sub(r"\$\{encodeSegment\([^)]*filename[^)]*\)\}", "a" * 32 + ".jpg", cand, flags=re.I)
                cand = re.sub(r"\$\{[^}]+\}|\$[A-Za-z0-9_]+", "10", cand)
                lead = "/context/" if (is_ctx and cand.startswith("v1/") and not cand.startswith(("v1/capabilities", "v1/runs"))) else "/"
                norm = _normalize_client_route(lead + cand.lstrip("/"))
                if norm is not None:
                    for method in methods:
                        extracted.append((method, norm, f"AgentApi.kt:{lineno}"))
    return extracted


def _find_remote_route_allowlist_and_prefix_observability_violations(
    swift_client_sources: dict[str, str],
    android_api_src: str,
    rtc_transport_src: str,
    access_server_src: str,
    tailnet_diag_src: str,
) -> list[str]:
    """Verify every Swift/Android remote client route passes `rtc_transport.permitted_route()`
    and dynamic prefix observability routes stay in 1:1 bijection between Mac and Swift.
    """
    violations: list[str] = []

    # 1. Load real `permitted_route` from `rtc_transport_src` (fail-closed on SyntaxError or load error).
    ns: dict[str, object] = {}
    permitted_fn = None
    try:
        code = compile(rtc_transport_src, "Apps/MacApp/Access/rtc_transport.py", "exec")
        exec(code, ns)  # noqa: S102 — isolated pure-stdlib route table module
        candidate = ns.get("permitted_route")
        if callable(candidate):
            permitted_fn = candidate
        else:
            violations.append("Apps/MacApp/Access/rtc_transport.py: missing callable permitted_route(method, path)")
    except SyntaxError as exc:
        violations.append(f"Apps/MacApp/Access/rtc_transport.py: failed to parse Python AST ({exc.msg})")
    except Exception as exc:
        violations.append(f"Apps/MacApp/Access/rtc_transport.py: failed to load permitted_route ({type(exc).__name__})")

    if permitted_fn is not None:
        for label, routes, min_count in (
            ("Swift", _extract_swift_client_routes(swift_client_sources), 130),
            ("Android", _extract_android_client_routes(android_api_src), 90),
        ):
            if len(routes) < min_count:
                violations.append(
                    f"{label} route extractor found only {len(routes)} routes (expected >= {min_count})"
                )
                continue
            for method, sample_path, loc in routes:
                if (method, sample_path) in _LOCAL_ONLY_CLIENT_ROUTES:
                    continue
                if permitted_fn(method, sample_path) is None:
                    violations.append(
                        f"{label} client route {method} {sample_path} ({loc}) is rejected by rtc_transport.permitted_route()"
                    )

    # 2. Dynamic prefix observability bijection (`access_server.py:_LOGGED_PREFIXES` <-> `TailnetDiagnostics.category(_:)`).
    access_prefixes: set[str] | None = None
    try:
        access_tree = ast.parse(access_server_src)
    except SyntaxError as exc:
        violations.append(f"Apps/MacApp/Access/access_server.py: failed to parse Python AST ({exc.msg})")
        access_tree = None
    if access_tree is not None:
        access_prefixes = _ast_extract_module_string_sets(access_tree, {"_LOGGED_PREFIXES"}).get("_LOGGED_PREFIXES")
        if not access_prefixes or len(access_prefixes) < 3:
            violations.append(
                "Apps/MacApp/Access/access_server.py: missing or dynamically reassigned _LOGGED_PREFIXES tuple (expected >= 3 prefixes)"
            )

    diag_clean = _strip_c_style_comments(tailnet_diag_src)
    m_cat = re.search(r"\bstatic\s+func\s+category\s*\([^)]*\)[^{]*\{", diag_clean)
    cat_block = _extract_brace_block(diag_clean, m_cat.end() - 1) if m_cat else None
    if cat_block is None:
        violations.append("Apps/ClientUI/Network/TailnetDiagnostics.swift: could not locate static func category(_:)")
    elif access_prefixes is not None and len(access_prefixes) >= 3:
        diag_prefixes = set(re.findall(r'\.hasPrefix\(\s*"(/(?:momo|context)/v1/[^"]+)"\s*\)', cat_block[0]))
        if access_prefixes != diag_prefixes:
            violations.append(
                "Dynamic prefix observability mismatch between access_server.py:_LOGGED_PREFIXES and "
                f"TailnetDiagnostics.category(_:): only_in_mac={sorted(access_prefixes - diag_prefixes)}, "
                f"only_in_swift={sorted(diag_prefixes - access_prefixes)}"
            )

    return violations


def _find_summary_icon_whitelist_parity_violations(
    recording_summary_src: str,
    transcript_components_src: str,
) -> list[str]:
    """Ensure the 37 concrete SF Symbols whitelist & 6 color families + chat fallback stay in 1:1 parity
    between Mac Python (`recording_summary.py`) and Apple ClientUI (`TranscriptComponents.swift`)."""
    violations: list[str] = []
    try:
        rs_tree = ast.parse(recording_summary_src, filename="recording_summary.py")
    except SyntaxError as exc:
        return [f"recording_summary.py syntax error: {exc}"]

    py_groups: list[tuple[str, tuple[str, ...]]] = []
    for node in rs_tree.body:
        target_name = None
        value_node = None
        if isinstance(node, ast.AnnAssign) and isinstance(node.target, ast.Name):
            target_name = node.target.id
            value_node = node.value
        elif isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name):
            target_name = node.targets[0].id
            value_node = node.value
        if target_name == "SUMMARY_ICON_GROUPS" and value_node is not None:
            try:
                raw = ast.literal_eval(value_node)
                py_groups = [(str(g), tuple(str(s) for s in syms)) for g, syms in raw]
            except Exception as exc:
                violations.append(f"recording_summary.py: failed to evaluate SUMMARY_ICON_GROUPS: {exc}")
            break
    if not py_groups:
        return ["recording_summary.py: missing SUMMARY_ICON_GROUPS"]

    swift_block = re.search(
        r"static\s+let\s+groupedSymbols\s*:[^=]+=\s*\[(.*?)\n\s*\]",
        transcript_components_src,
        re.DOTALL,
    )
    if not swift_block:
        return ["TranscriptComponents.swift: missing TranscriptIconCatalog.groupedSymbols"]
    swift_groups: list[tuple[str, tuple[str, ...]]] = []
    for m in re.finditer(r"\(\.([a-z]+)\s*,\s*\[([^\]]*)\]\)", swift_block.group(1)):
        grp = m.group(1)
        syms = tuple(re.findall(r'"([^"]+)"', m.group(2)))
        swift_groups.append((grp, syms))

    if py_groups != swift_groups:
        violations.append(
            f"Summary icon whitelist mismatch between Python ({py_groups}) and Swift ({swift_groups})"
        )
    all_syms = [s for _, syms in py_groups for s in syms]
    if len(all_syms) != 37 or len(set(all_syms)) != 37:
        violations.append(f"Expected exactly 37 unique concrete SF Symbols, got {len(all_syms)} ({len(set(all_syms))} unique)")
    if "bubble.left" not in all_syms:
        violations.append("Summary icon whitelist must include neutral fallback `bubble.left`")
    forbidden = [s for s in all_syms if s == "sparkles" or s.startswith("figure.")]
    if forbidden:
        violations.append(f"Summary icon whitelist must exclude sparkles and stick-figure icons: {forbidden}")
    return violations


def main() -> int:
    # 1. HTTP/1.1 keep-alive & explicit Content-Length on 416 in context_server.py
    ctx = read("Apps/MacApp/Context/context_server.py")
    check('protocol_version = "HTTP/1.1"' in ctx,
          "context_server.py: Handler must set protocol_version = 'HTTP/1.1' for keep-alive")
    m416 = re.search(r"send_response\(416\)[\s\S]{0,240}end_headers\(\)", ctx)
    check(bool(m416 and "Content-Length" in m416.group(0)),
          "context_server.py: HTTP 416 response must send explicit Content-Length for HTTP/1.1 keep-alive")

    # Direct background OpenAI clients must give retry ownership to the durable queue.
    for file in (
        "Runtime/superagent_gateway.py",
        "Runtime/backends/direct_http/oneshot.py",
        "Context/interest_reading.py",
        "Runtime/life_illustration_generator.py",
    ):
        module = ast.parse(read("Apps/MacApp/" + file))
        for node in ast.walk(module):
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id == "OpenAI":
                if any(arg.arg is None for arg in node.keywords):
                    continue  # Configured kwargs also carry provider-specific headers and transports.
                check(any(arg.arg == "max_retries" and isinstance(arg.value, ast.Constant) and arg.value.value == 0
                          for arg in node.keywords), f"{file}:{node.lineno}: background OpenAI client must disable SDK retries")

    # 2. Voiceprint schema init caching (avoid per-request executescript)
    vp = read("Apps/MacApp/Context/voiceprint_store.py")
    check("_VOICEPRINT_SCHEMA_READY_PATHS" in vp,
          "voiceprint_store.py: init_voiceprint_schema must cache schema-ready DB paths")

    # 3. No per-chunk os.fsync inside normal batch/single ingestion hot path
    pipe = read("Apps/MacApp/Context/audio_pipeline.py")
    for fn_name in ("def ingest_audio_chunk(", "def ingest_audio_chunks_batch("):
        idx = pipe.find(fn_name)
        check(idx != -1, f"audio_pipeline.py: missing {fn_name}")
        if idx != -1:
            next_def = pipe.find("\n    def ", idx + len(fn_name))
            body = pipe[idx : next_def if next_def != -1 else len(pipe)]
            check("os.fsync(" not in body,
                  f"audio_pipeline.py: {fn_name} must not call os.fsync() on normal ingestion hot path")

    # 4. Idempotency-Key on idempotent audio/speech POST endpoints + bounded status timeouts
    speech_client = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/SpeechBackendClient.swift")
    for fn_sig in (
        "func uploadAudioChunk(",
        "func uploadAudioChunksBatch(",
        "func audioChunkBatchStatus(",
        "func requestRetranscribe(",
        "func dictateAudio(",
        "func rematchVoiceprints(",
        "func claimUnclaimedGuest(",
        "func dismissUnclaimedGuest(",
    ):
        idx = speech_client.find(fn_sig)
        check(idx != -1, f"SpeechBackendClient.swift: missing {fn_sig}")
        if idx != -1:
            next_fn = speech_client.find("\n    public func ", idx + len(fn_sig))
            body = speech_client[idx : next_fn if next_fn != -1 else len(speech_client)]
            check('"Idempotency-Key"' in body,
                  f"SpeechBackendClient.swift: {fn_sig} must set Idempotency-Key for safe Tailscale retry")
    m_status = re.search(r"func transcriptionStatus\([\s\S]{0,220}timeout:\s*(\d+)", speech_client)
    check(bool(m_status and int(m_status.group(1)) <= 20),
          "SpeechBackendClient.swift: transcriptionStatus() must specify an explicit timeout <= 20s")

    # 5. EmbeddedTailnetTransport must not retry .timedOut on large bodies (> 32 KB)
    transport = read("Apps/ClientUI/Network/EmbeddedTailnetTransport.swift")
    check("code == .timedOut" in transport and "32 * 1024" in transport,
          "EmbeddedTailnetTransport.swift: must fail fast on .timedOut for bodies > 32 KB")

    # 5b. Rebindable per-lane h2c client bridge, h2c Mac proxy, in-memory wake/ping/login,
    #     submitMessage Idempotency-Key + scaled timeout, live-SSE isolation, and 10s/45s SSE headroom
    momo_proxy = read("Vendor/TailscaleKit/momo_proxy.go")
    check("h2c.NewHandler(" in momo_proxy
          and bool(re.search(r"ResponseHeaderTimeout:\s*310 \* time\.Second", momo_proxy))
          and bool(re.search(r"DisableCompression:\s*true", momo_proxy))
          and "momoTrackingListener" in momo_proxy
          and "CloseAll()" in momo_proxy,
          "momo_proxy.go: must serve h2c via h2c.NewHandler with ResponseHeaderTimeout >= 310s, DisableCompression, and CloseAll()")
    momo_bridge = read("Vendor/TailscaleKit/momo_client_bridge.go")
    for sym in ("func TsnetMoMoWake(", "func TsnetMoMoLoginInteractive("):
        check(sym in momo_bridge, f"momo_client_bridge.go: missing {sym}")
    embedded_tailnet = read("Apps/ClientUI/Network/EmbeddedTailnet.swift")
    check("openDirectByteStream(" in embedded_tailnet
          and "openWithHedge(" in embedded_tailnet,
          "EmbeddedTailnet.swift: must route traffic through direct in-memory FFI lanes with unified optimistic wake/idle hedge")
    shared_conv = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/SharedConversation.swift")
    m_submit = re.search(r"public func submitMessage\([\s\S]{0,1400}", shared_conv)
    check(bool(m_submit and "operationID: operationID" in m_submit.group(0) and "32 * 1024" in m_submit.group(0)),
          "SharedConversation.swift: submitMessage must pass operationID (Idempotency-Key) and scale timeout for >32 KB bodies")
    remote_store = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/RemoteTaskStore.swift")
    check("subscription?.isConnected == true" in remote_store and "confirmedInCurrentForeground" in remote_store,
          "RemoteTaskStore.swift: must keep global connection ready on single RPC timeout while live SSE is healthy")
    agent_client = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/AgentClient.swift")
    check("idleTimeout: TimeInterval = 45" in agent_client,
          "AgentClient.swift: conversationEvents default idleTimeout must be 45s")
    conv_events = read("Apps/MacApp/Runtime/conversation_events.py")
    check("heartbeat=10" in conv_events,
          "conversation_events.py: subscribe default heartbeat must be 10s")
    access_py = read("Apps/MacApp/Access/access_server.py")
    check("timeout=10.0" in access_py,
          "access_server.py: SSE keepalive interval must be 10.0s")

    # 6. MacAudioUploadStore must skip legacy complete chunks when upload_state IS NULL
    store = read("Packages/MoMoAgentKit/Sources/MoMoArchive/MacAudioUploadStore.swift")
    check("u.upload_state IS NULL AND (j.state IS NULL OR j.state != 'complete')" in store,
          "MacAudioUploadStore.swift: must exclude legacy settled chunks (j.state = 'complete') from auto-backfill")

    # 7. AudioUploadCoordinator adaptive sizing + non-blocking pollTask
    uploader = read("Apps/iPhoneApp/Application/Uploading/AudioUploadCoordinator.swift")
    check("adaptiveMaxChunksPerBatch" in uploader and "downshiftAfterTransportFailure" in uploader,
          "AudioUploadCoordinator.swift: must implement adaptive slow-start and transport-failure downshift")
    m_poll = re.search(r"pollTask = Task[\s\S]{0,3200}?\n        \}\n    \}", uploader)
    check(bool(m_poll), "AudioUploadCoordinator.swift: could not inspect pollTask")
    if m_poll:
        poll_body = m_poll.group(0)
        # Disallow direct synchronous await on syncRemoteTranscriptsFromMac inside pollTask while loop
        lines = [ln.strip() for ln in poll_body.splitlines()]
        sync_direct_await = any(
            ln == "await self.syncRemoteTranscriptsFromMac()" for ln in lines
        )
        check(not sync_direct_await,
              "AudioUploadCoordinator.swift: pollTask must not synchronously await syncRemoteTranscriptsFromMac()")

    # 8. Audio route observability in BOTH TailnetDiagnostics.swift and access_server.py
    diag = read("Apps/ClientUI/Network/TailnetDiagnostics.swift")
    access = read("Apps/MacApp/Access/access_server.py")
    for route in (
        "/context/v1/audio/chunks",
        "/context/v1/audio/chunks/batch",
        "/context/v1/audio/chunks/batch-status",
        "/context/v1/audio/stream",
        "/context/v1/transcription/status",
    ):
        check(f'"{route}"' in diag,
              f"TailnetDiagnostics.swift: missing route category for {route}")
        check(f"'{route}'" in access or f'"{route}"' in access,
              f"access_server.py: missing phone-link.log route for {route}")

    # 8b. Dynamic bijection: every exact static route in TailnetDiagnostics.category(_:) must match
    #     access_server.py public_application routes (and vice versa), preventing one-sided observability drift.
    m_diag_cat = re.search(r"exactCategories:\s*\[String:\s*String\]\s*=\s*\[([\s\S]*?)\n\s*\]", diag)
    m_access_routes = re.search(r"routes = \{([\s\S]*?)\}", access)
    check(bool(m_diag_cat and m_access_routes),
          "TailnetDiagnostics.swift / access_server.py: could not locate route observability allowlists")
    if m_diag_cat and m_access_routes:
        diag_exact = set(re.findall(r'"(/[^"]+)":', m_diag_cat.group(1)))
        access_exact = set(re.findall(r"""['"](/[^'"]+)['"]""", m_access_routes.group(1)))
        check(len(diag_exact) >= 20 and diag_exact == access_exact,
              f"TailnetDiagnostics.swift vs access_server.py route observability mismatch: "
              f"only_in_swift={sorted(diag_exact - access_exact)}, only_in_mac={sorted(access_exact - diag_exact)}")

    # 8c. Chat renderer raw-HTML escape invariant: marked.use must keep escaping raw HTML tokens so
    #     model output cannot inject live <pre><code class="language-momo-choices"> or raw DOM tags.
    chat_js_early = read("Apps/iPhoneApp/Features/Assistant/Rendering/Web/chat.js")
    check("html(token) { return escape(token.text); }" in chat_js_early,
          "chat.js: marked renderer must escape raw HTML tokens via html(token) { return escape(token.text); }")

    # 9. Retention reclaim must require verified upload_state = 'uploaded' + remote_sha256 + j.state = 'complete'
    retention = read("Packages/MoMoAgentKit/Sources/MoMoArchive/Retention.swift")
    check("func pruneUploadedMacAudio(" in retention
          and "u.upload_state = 'uploaded'" in retention
          and "u.remote_sha256 IS NOT NULL" in retention
          and "j.state = 'complete'" in retention,
          "Retention.swift: pruneUploadedMacAudio must require verified upload_state, remote_sha256, and settled transcription")

    # 10. Connection Manager T3/Orca invariants & persistent multiplexed Relay
    conn_mgr = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneMacConnectionManager.swift")
    check("backoffResetAfter" in conn_mgr
          and "isProbingLiveSession" in conn_mgr
          and "func recordRuntimeEpoch(" in conn_mgr
          and "case silentSocket" not in conn_mgr
          and "case liveness" not in conn_mgr
          and "case longForeground" not in conn_mgr,
          "PhoneMacConnectionManager.swift: must keep stability window, non-disruptive live probe, and runtime_epoch tracking while omitting obsolete silentSocket/liveness/longForeground workarounds")
    relay_transport = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/RelayTransport.swift")
    check("private actor RelaySessionPool" in relay_transport
          and "t: \"hcancel\"" in relay_transport
          and "struct RelayPingPolicy" in relay_transport
          and "poolGeneration" in relay_transport
          and "func markNeedsReset(" in relay_transport,
          "RelayTransport.swift: must multiplex concurrent streams with hcancel, 2-strike traffic-aware ping policy, poolGeneration fencing, and self-contained markNeedsReset()")
    native_relay_host_src = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/NativeRelayHost.swift")
    check("stabilityResetSeconds" in native_relay_host_src
          and "idleRoomSeconds" in native_relay_host_src
          and "controlSendTimeoutSeconds" in native_relay_host_src,
          "NativeRelayHost.swift: must enforce stability-window backoff reset, idle room reaping, and bounded control writes")
    check("runtime_epoch" in access_py,
          "access_server.py: must emit runtime_epoch in connection_metadata for stale-handle detection")

    # 11. Remote Desktop UU-style low-latency invariants (zero-alloc multi-source UDP bridge, NV12 zero-copy, async capture, fast in-process input)
    momo_media = read("Vendor/TailscaleKit/momo_media.go")
    check("ReadFromUDPAddrPort" in momo_media and "allowedSources" in momo_media,
          "momo_media.go: must use zero-alloc ReadFromUDPAddrPort and multi-source local candidate pinning")
    vid_capture = read("Apps/MacApp/Desktop/DesktopVideoCapture.swift")
    check("kCVPixelFormatType_420YpCbCr8BiPlanarFullRange" in vid_capture,
          "DesktopVideoCapture.swift: must capture native hardware zero-copy NV12 (420f) directly for VideoToolbox")
    vid_host = read("Apps/MacApp/Desktop/DesktopVideoHost.swift")
    check("captureStartTask = Task" in vid_host and "performFastInput(" in vid_host,
          "DesktopVideoHost.swift: must start SCStream asynchronously after offer answer and use in-process fast input")
    desktop_rtc = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentRTC/DesktopRTC.swift")
    check("momo-desktop-fast-v1" in desktop_rtc
          and "iceCheckMinInterval" in desktop_rtc
          and "maintainResolution" in desktop_rtc
          and "maintainFramerate.rawValue" not in desktop_rtc
          and "setBweMinBitrateBps(" in desktop_rtc,
          "DesktopRTC.swift: must configure 20ms ICE pacing, fast DataChannel, maintainResolution (never maintainFramerate), and explicit BWE floor")
    desktop_view = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneDesktopView.swift")
    desktop_canvas = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneDesktopCanvas.swift")
    check(".ignoresSafeArea(.keyboard" in desktop_view
          and "keyboardWillChangeFrameNotification" in desktop_canvas
          and "enum DesktopInputMode" in desktop_canvas,
          "PhoneDesktopView/Canvas: must ignore keyboard safe area (adjusting scroll inset instead of shrinking screen) and support direct+trackpad interaction")

    # 12. Connection robustness overhaul invariants (Direct in-memory FFI, smart auto proxy,
    #     chunked 8 MiB E2EE relay + wake, active multi-route failover, silent-recovery grace UI)
    direct_go = read("Vendor/TailscaleKit/momo_direct_http.go")
    for sym in ("func TsnetMoMoStreamAlloc(", "func TsnetMoMoStreamOpenAsync(", "func TsnetMoMoStreamReadAsync(", "func TsnetMoMoStreamClose("):
        check(sym in direct_go, f"momo_direct_http.go: missing {sym}")
    proxy_go = read("Vendor/TailscaleKit/momo_proxy_apple.go")
    check('policy.mode == "auto"' in proxy_go and "clearAutoDirectCache" in proxy_go and "isDirectPublicIP" in proxy_go,
          "momo_proxy_apple.go: must implement direct-first auto proxy mode with Fake-IP rejection and cache clearing")
    proxy_swift = read("Apps/ClientUI/Network/TailnetProxySettings.swift")
    check("case auto" in proxy_swift and "mode: Mode = .auto" in proxy_swift,
          "TailnetProxySettings.swift: must default to smart direct-first .auto proxy mode")
    check("openDirectByteStream(" in embedded_tailnet and "controlPlaneHealthy" in embedded_tailnet,
          "EmbeddedTailnet.swift: must support direct in-memory FFI streaming and control-plane health self-healing")
    check("openDirectByteStream(" in transport,
          "EmbeddedTailnetTransport.swift: must route production traffic through direct in-memory FFI")
    check("isSilentRecovering" in conn_mgr,
          "PhoneMacConnectionManager.swift: must expose isSilentRecovering grace window for 1st automatic retry")
    check("hreq_start" in relay_transport and "hreq_chunk" in relay_transport and "hreq_end" in relay_transport,
          "RelayTransport.swift: must support chunked encrypted request streaming (>256 KiB up to 8 MiB)")
    check("hreq_start" in native_relay_host_src and "public func wake(" in native_relay_host_src,
          "NativeRelayHost.swift: must reassemble chunked uploads and support immediate wake() reconnect")
    check("'/tunnel/wake'" in access_py and "'/tunnel/backup-relay'" in access_py,
          "access_server.py: must expose /tunnel/wake and /tunnel/backup-relay control routes")
    phone_remote = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneRemoteAgent.swift")
    check("func failoverToAlternateRoute(" in phone_remote and "ConnectionRouteRacer.selectRoute(" in phone_remote,
          "PhoneRemoteAgent.swift: must actively race & fail over to alternate routes on transient disconnect")

    # 13. Red-team hardening invariants (no ping deadlock, OS-routed netns-disabled tsnet + PAC/SOCKS5,
    #     route catalog reconciliation/failover backoff, backupRelay UI diff, native macOS Swift relay host)
    relay_cipher = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/RelayCipher.swift")
    check("PingRaceState" in relay_cipher and "relaySendWebSocketPing(" in relay_transport,
          "RelayTransport.swift + RelayCipher.swift: ping timeout must use shared one-shot PingRaceState instead of blocking TaskGroup")
    socks_go = read("Vendor/TailscaleKit/momo_socks_bridge.go")
    check("netns.SetEnabled(false)" in proxy_go
          and "makePhysicalBoundDialer" not in proxy_go
          and "ttlSingleFlight" in proxy_go
          and "autoDirectCache" in proxy_go
          and "momo_eval_pac_script" in proxy_go
          and "socksBridgeURL" in proxy_go
          and "func socksBridgeURL(" in socks_go,
          "TailscaleKit proxy: must disable netns IP_BOUND_IF, singleflight-dedupe OS-routed probes, and support native PAC + authenticated SOCKS5 bridge")
    native_relay_swift = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/NativeRelayHost.swift")
    desktop_relay_coord = read("Apps/MacApp/Desktop/DesktopRelayCoordinator.swift")
    desktop_model = read("Apps/MacApp/Desktop/DesktopModel.swift")
    check("public actor NativeRelayHost" in native_relay_swift
          and "final class DesktopRelayCoordinator" in desktop_relay_coord
          and '"--native-relay"' in desktop_model
          and "handleNetworkPathChange(" in relay_transport
          and "handleNetworkPathChange(" in phone_remote,
          "Native Relay stack: Mac must run NativeRelayHost via URLSessionWebSocketTask (--native-relay) and iPhone RelayTransport must reset on NWPathMonitor route changes")
    check("struct NetworkPathChangeEvaluator" in embedded_tailnet
          and '"startup-auto-wake-break-derp"' in embedded_tailnet,
          "EmbeddedTailnet.swift: must detect VPN/TUN toggles via NetworkPathChangeEvaluator and self-heal NoState control-plane stalls")
    routes_swift = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/ConnectionRoutes.swift")
    check("func eligibleFailoverRoutes(" in routes_swift and "func promoting(" in routes_swift,
          "ConnectionRoutes.swift: must provide backoff-aware eligibleFailoverRoutes and history-preserving promoting")
    check("a.backupRelay == b.backupRelay" in desktop_model,
          "DesktopModel.swift: isStatusEquivalentIgnoringMinorHeartbeat must compare backupRelay changes")

    # 14. High-RTT Today API budget, SQLite single-connection archive caching, prefetch lane isolation,
    #     and iOS horizontal pager anti-freeze invariants
    ir_py = read("Apps/MacApp/Context/interest_reading.py")
    check("_CONV_BRIEFING_CACHE" in ir_py
          and '"edition_summaries": editions' in ir_py
          and "def _load_feedback_sets_conn(" in ir_py,
          "interest_reading.py: load_today_edition must cache conversation.sqlite scan, avoid N+1 queries, and embed edition_summaries for single-RTT refresh")
    ir_store = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/InterestReadingStore.swift")
    check("today-cache.json" in ir_store
          and "inFlightDayTasks" in ir_store
          and "edition.editionSummaries.isEmpty" in ir_store,
          "InterestReadingStore.swift: must use single-RTT embedded summaries, coalesce in-flight day fetches, and persist multi-day cache")
    check('X-MoMo-Prefetch' in transport,
          "EmbeddedTailnetTransport.swift: must isolate X-MoMo-Prefetch background prefetches off the .interactive lane")
    today_ui = read("Apps/ClientUI/TodayMagazineView.swift")
    check("struct TodayPagerSnapshot" in today_ui
          and "class TodayPagerController" in today_ui
          and "func snapMisalignedPager(" in today_ui
          and "@State private var pagerPhase" not in today_ui,
          "TodayMagazineView.swift: horizontal day pager must keep phase in non-Observable controller and auto-snap idle misalignment")

    # 15. Source-revision/job consistency, non-blocking local-first tab appear, and idle foreground polling budgets
    ctx_store = read("Apps/MacApp/Context/context_store.py")
    fn_speaker_refresh = _extract_python_function(ctx_store, "refresh_mac_source_speakers", class_name="ContextStore") or ""
    check(bool(fn_speaker_refresh
               and "UPDATE jobs SET state='superseded'" in fn_speaker_refresh
               and "INSERT OR IGNORE INTO jobs" in fn_speaker_refresh),
          "context_store.py: refresh_mac_source_speakers must supersede old unadmitted jobs and enqueue the new revision")
    daily_py = read("Apps/MacApp/Context/daily_review.py")
    check("def _reconcile_pending_source_jobs_in_transaction(" in daily_py
          and "_reconcile_pending_source_jobs_in_transaction(store)" in daily_py,
          "daily_review.py: enqueue must reconcile stale/deleted unadmitted pending jobs to prevent Conflict loops")
    phone_runtime = read("Apps/iPhoneApp/Bootstrap/PhoneRuntime.swift")
    m_lib_appear = re.search(r"func refreshLibraryOnAppear\(\) async \{[\s\S]{0,1200}?\n    \}", phone_runtime)
    check(bool(m_lib_appear
               and m_lib_appear.group(0).find("await library.timeline.refresh()") != -1
               and m_lib_appear.group(0).find("await library.timeline.refresh()")
               < m_lib_appear.group(0).find("syncRemoteTranscriptsFromMac")),
          "PhoneRuntime.swift: refreshLibraryOnAppear must refresh local timeline before launching remote DERP sync")
    phone_remote_view = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneRemoteView.swift")
    check("async let memories:" in phone_remote_view and "async let reading:" in phone_remote_view,
          "PhoneRemoteView.swift: chat tab .task must refresh memories and Today concurrently with async let")
    phone_ctx_sync = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneContextSync.swift")
    check("var foregroundPollInterval: Duration" in phone_ctx_sync
          and "func refreshMemories(minimumInterval:" in phone_ctx_sync
          and "lastReviewStatusAt" in phone_ctx_sync,
          "PhoneContextSync.swift: must use adaptive idle foreground polling, minimumInterval throttling, and throttled /v1/status")
    life_store = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/LifeIllustrationStore.swift")
    check("private var pollingInterval: Duration" in life_store and ".seconds(60)" in life_store,
          "LifeIllustrationStore.swift: must relax idle foreground polling to 60s when no illustrations are pending")
    check("hasUnsettledRemote" in uploader and "syncInterval: TimeInterval = (busyUploading || hasUnsettledRemote) ? 10 : 45" in uploader,
          "AudioUploadCoordinator.swift: idle foreground transcript polling must back off to 45s when no uploads or unsettled chunks exist")
    timeline_model = read("Apps/iPhoneApp/Features/Library/TimelineModel.swift")
    check("timeline-cache-v1.json" in timeline_model
          and "func preloadAdjacentDays(" in timeline_model
          and "loaded.archive == currentRevision" in timeline_model
          and "hydrateCachedSummaries(for: filtered)" in timeline_model
          and "queueSummaries([value])" in timeline_model
          and not re.search(r"queueSummaries\((?:filtered|(?:currentW|w)indows)\b", timeline_model),
          "TimelineModel.swift: must persist local timeline-cache-v1.json, preload adjacent days, reuse unchanged day in loadWindow, and avoid full-day reload storm on summary completion")
    check("awaitRemoteSync: Bool = false" in phone_runtime,
          "PhoneRuntime.swift: refresh() must default awaitRemoteSync=false so cold start and foreground resume never block local transcripts on DERP")
    timeline_archive = read("Packages/MoMoAgentKit/Sources/MoMoArchive/Timeline.swift")
    check("cachedLatestTimelineDay" in timeline_archive,
          "Timeline.swift: latestTimelineDay() must cache by (dataVersion, timelineRevision) alongside earliestTimelineDay()")

    # 16. Repo-wide structural pattern sweeps (prevent fix-one-site, miss-siblings regressions)
    swift_roots = [ROOT / "Apps", ROOT / "Packages"]
    pager_state_re = re.compile(r"@State\s+(?:private\s+)?var\s+\w*pagerPhase\b")
    for base_dir in swift_roots:
        if not base_dir.exists():
            continue
        for swift_file in sorted(base_dir.rglob("*.swift")):
            rel = swift_file.relative_to(ROOT).as_posix()
            text = swift_file.read_text(encoding="utf-8", errors="replace")
            if pager_state_re.search(text):
                FAILURES.append(
                    f"{rel}: horizontal pager must keep pagerPhase in a non-@Observable controller, never @State"
                )
            # Strip single-line comments before scanning for active .maintainFramerate usage
            code_only = "\n".join(ln.split("//", 1)[0] for ln in text.splitlines())
            if "normalizedHTML" in code_only:
                for match in re.finditer(r"func\s+normalizedHTML\s*\(\s*_\s+(\w+)\s*:\s*String\s*\)[^{]*\{(.*?)\n    \}", code_only, re.S):
                    source, body = match.groups()
                    check(not re.search(rf"\b{source}\s*\.\s*(?:lowercased|range|trimmingCharacters)\s*\(", body),
                          f"{rel}: inspect a bounded HTML header before scanning for preview metadata")
            if ".maintainFramerate" in code_only:
                FAILURES.append(
                    f"{rel}: must not use .maintainFramerate degradation preference (crushes crisp desktop text to 360p under RTT jitter)"
                )

    # Every SQL producer under Apps/MacApp/Context/ that mutates sources.revision must reconcile unadmitted jobs
    context_dir = ROOT / "Apps/MacApp/Context"
    update_sources_rev_re = re.compile(
        r"(?:UPDATE\s+sources\s+SET[\s\S]{0,180}\brevision\s*=|ON\s+CONFLICT[\s\S]{0,120}DO\s+UPDATE[\s\S]{0,160}\brevision\s*=)",
        re.IGNORECASE,
    )
    for py_file in sorted(context_dir.glob("*.py")):
        rel = py_file.relative_to(ROOT).as_posix()
        text = py_file.read_text(encoding="utf-8", errors="replace")
        for match in update_sources_rev_re.finditer(text):
            # Ignore non-sources tables (e.g. facts/documents/metadata ON CONFLICT)
            snippet_before = text[max(0, match.start() - 120) : match.end()]
            if "sources" not in snippet_before.lower():
                continue
            if rel != "Apps/MacApp/Context/context_store.py":
                FAILURES.append(
                    f"{rel}: must not mutate sources.revision outside context_store.py atomic job reconciliation"
                )
            else:
                # Inspect the enclosing method body to verify jobs are reconciled alongside sources.revision
                method_start = text.rfind("\n    def ", 0, match.start())
                method_end = text.find("\n    def ", match.end())
                method_body = text[
                    (method_start if method_start != -1 else 0) : (method_end if method_end != -1 else len(text))
                ]
                check(
                    "UPDATE jobs SET state='superseded'" in method_body,
                    f"{rel}: method updating sources.revision near offset {match.start()} must atomically supersede stale unadmitted jobs",
                )

    # 17. iOS pure UIKit chat composer (zero UIHostingController / TextKit 1 / markedTextRange isolation) and non-blocking JournalWriter
    client_controls = read("Apps/ClientUI/ClientControls.swift")
    composer_surface = read("Apps/ClientUI/ComposerSurface.swift")
    personal_agent_brand = read("Apps/ClientUI/PersonalAgentBrand.swift")
    check(".onChange(of: text) { if focused { onCompose() } }" not in client_controls
          and "@State private var nativeFocused" not in client_controls
          and "NativeChatComposerBarRepresentable(" in client_controls
          and "store?.hasDraftContent" in client_controls,
          "ClientControls.swift: must delegate iOS ClientComposer to NativeChatComposerBarRepresentable, avoid @State nativeFocused rebuilds, check store?.hasDraftContent on macOS, and never fire onCompose() on every keystroke")
    check("final class NativeChatComposerBarView: UIView" in composer_surface
          and "final class ComposerUITextView: UITextView" in composer_surface
          and "makeTextKit1Stack()" in composer_surface
          and "NSLayoutManager()" in composer_surface
          and "let composerBar: NativeChatComposerBarView" in composer_surface
          and "composerHost" not in composer_surface
          and "sizingOptions = [.intrinsicContentSize]" not in composer_surface
          and "struct NativeComposerTextView: UIViewRepresentable" not in composer_surface
          and "func closestPosition(to point: CGPoint)" not in composer_surface
          and "recalculateHeightIfNeeded" not in composer_surface
          and "override var intrinsicContentSize: CGSize" in composer_surface
          and "UIView.noIntrinsicMetric" in composer_surface
          and "setContentCompressionResistancePriority(.defaultLow, for: .horizontal)" in composer_surface
          and "isScrollEnabled = true" in composer_surface
          and "isScrollEnabled = shouldScroll" not in composer_surface
          and "supportsAdaptiveImageGlyph = false" in composer_surface
          and "guard !isMarked else { return }" in composer_surface
          and "private func scheduleFocus(" in composer_surface
          and "contentBottomConstraint" in composer_surface
          and "contentHost.view.bottomAnchor.constraint(equalTo: composerBar.topAnchor" not in composer_surface
          and "preferredAssetRepresentationMode = .current" in composer_surface
          and "withThrowingTaskGroup" in composer_surface
          and "addAttachmentsAsync(" in composer_surface,
          "ComposerSurface.swift: iOS composer must be pure UIKit NativeChatComposerBarView with TextKit 1 NSLayoutManager, decoupled contentHost (no keyboard/composer frame resize), concurrent native-format photo import, off-MainActor addAttachmentsAsync, zero composerHost UIHostingController/sizingOptions, zero closestPosition override or layoutSubviews height loop, strict markedTextRange isolation, permanent isScrollEnabled=true, disabled adaptive image glyphs, and deferred programmatic focus")
    check("NonFocusableAvatarWKWebView" in personal_agent_brand
          and "override var canBecomeFirstResponder: Bool { false }" in personal_agent_brand,
          "PersonalAgentBrand.swift: iOS Avatar WKWebView must refuse firstResponder so it never competes with ComposerUITextView")
    coalesced_writer = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/CoalescedJSONWriter.swift")
    check("draftExternalRevision" in remote_store
          and "private let stateLock = NSLock()" in coalesced_writer
          and "private let ioLock = NSLock()" in coalesced_writer
          and "func scheduleBackgroundDrain(" in coalesced_writer,
          "RemoteTaskStore.swift: must track draftExternalRevision separately from user typing and separate JournalWriter stateLock from disk ioLock to avoid MainActor priority inversion")
    check("struct PhoneTranscriptHost" in phone_remote_view
          and "struct PhoneHomeSuggestionsHost" in phone_remote_view
          and "final class ConversationViewportState" in phone_remote_view
          and "@State private var viewport = CGRect.zero" not in phone_remote_view,
          "PhoneRemoteView.swift: must isolate transcript/suggestions/viewport hosts so typing and keyboard animations never rebuild the conversation or WKWebView")
    page_surface = read("Apps/ClientUI/ClientPageSurface.swift")
    for violation in _find_phone_header_viewport_violations(page_surface):
        FAILURES.append(f"PhoneHeaderViewport contract: {violation}")

    provider_quota = read("Apps/MacApp/Runtime/provider_quota.py")
    codex_reader_src = _extract_python_function(provider_quota, "_read_codex_oauth_credentials") or ""
    codex_reader_tree = ast.parse(codex_reader_src) if codex_reader_src else None
    codex_reader_literals = (
        {
            node.value
            for node in ast.walk(codex_reader_tree)
            if isinstance(node, ast.Constant) and isinstance(node.value, str)
            and not (
                isinstance(codex_reader_tree.body[0], ast.FunctionDef)
                and codex_reader_tree.body[0].body
                and isinstance(codex_reader_tree.body[0].body[0], ast.Expr)
                and codex_reader_tree.body[0].body[0].value is node
            )
        }
        if codex_reader_tree is not None and codex_reader_tree.body
        else set()
    )
    codex_reader_names = (
        {
            node.id for node in ast.walk(codex_reader_tree) if isinstance(node, ast.Name)
        } | {
            node.attr for node in ast.walk(codex_reader_tree) if isinstance(node, ast.Attribute)
        }
        if codex_reader_tree is not None
        else set()
    )
    check(
        bool(codex_reader_src)
        and "CODEX_HOME" not in codex_reader_literals
        and ".codex" not in codex_reader_literals
        and "get_codex_auth_status" not in codex_reader_names
        and "suppress" not in codex_reader_names
        and "auth.json" in codex_reader_literals,
        "provider_quota.py: _read_codex_oauth_credentials must read MoMo's auth.json strictly read-only without CODEX_HOME/.codex fallback, disk-mutating get_codex_auth_status, or blanket suppress",
    )

    desktop_model = read("Apps/MacApp/Desktop/DesktopModel.swift")
    desktop_conn = read("Apps/MacApp/Desktop/DesktopModelConnection.swift")
    desktop_views = read("Apps/MacApp/Desktop/DesktopViews.swift")
    desktop_conn_funcs = {name: body for name, _, body in _extract_swift_functions(desktop_conn)}
    refresh_quota_body = desktop_conn_funcs.get("refreshModelQuota", "")
    apply_account_body = desktop_conn_funcs.get("applyModelAccount", "")
    provider_didset_match = re.search(
        r"var\s+modelProvider\s*=\s*DesktopModelProvider\.codex\s*\{([\s\S]*?)\n    \}",
        _strip_swift_comments_and_strings(desktop_model),
    )
    provider_didset_body = provider_didset_match.group(1) if provider_didset_match else ""
    check(
        "private(set) var activeModel: DesktopSavedModelSelection?" in desktop_model
        and bool(provider_didset_body)
        and "modelQuota" not in provider_didset_body
        and "lifeIllustrations" not in provider_didset_body,
        "DesktopModel.swift: committed activeModel must stay decoupled from draft modelProvider (modelProvider.didSet must never wipe modelQuota or lifeIllustrations)",
    )
    check(
        bool(refresh_quota_body)
        and "activeModel" in refresh_quota_body
        and "modelProvider" not in refresh_quota_body
        and "activeModelProvider" in apply_account_body,
        "DesktopModelConnection.swift: refreshModelQuota and applyModelAccount global quota/illustration updates must anchor strictly to activeModel, never unsaved draft modelProvider",
    )
    desktop_views_clean = _strip_swift_comments_and_strings(desktop_views)
    check(
        "model.activeModel != nil" in desktop_views_clean
        and "model.activeModelProvider == .agy" in desktop_views_clean
        and "model.modelProvider == .agy" not in desktop_views_clean,
        "DesktopViews.swift: Settings quota card and Antigravity capability sections must read committed activeModel/activeModelProvider instead of draft modelProvider",
    )

    # 17b. Vendor/HermesAgent fully retired — zero imports or bundled artifacts may remain
    check(
        not (ROOT / "Vendor/HermesAgent").exists()
        and not (ROOT / "Vendor/HermesAgent.UPSTREAM.json").exists()
        and not (ROOT / "Apps/MacApp/MemoryUI").exists()
        and not (ROOT / "Apps/MacApp/Desktop/MemoryWeb").exists(),
        "Vendor/HermesAgent, HermesAgent.UPSTREAM.json, and dead Hermes StarMap UI (MemoryUI/MemoryWeb) must remain removed",
    )
    hermes_import_violations = _find_retired_hermes_import_violations(ROOT)
    check(
        not hermes_import_violations,
        "Zero Python modules may import retired Vendor/HermesAgent packages (hermes_cli/hermes_constants/hermes_state/agent/gateway/tools/pm): "
        + "; ".join(hermes_import_violations[:5]),
    )

    # 18. Context-pack per-section budgeting & full-window connector retention
    ir_py = read("Apps/MacApp/Context/interest_reading.py")
    check("pack_json[:" not in ir_py and "_serialize_budgeted_context_pack(" in ir_py,
          "interest_reading.py: must use per-section budgeting (_serialize_budgeted_context_pack) instead of global pack_json[:N] truncation")
    conn_py = read("Apps/MacApp/Context/connectors.py")
    check('"awaiting_reply"' in conn_py and "int(limit) * 6" not in conn_py,
          "connectors.py: recent_connector_digest must scan the full window per thread and reserve awaiting_reply DMs instead of limit * 6 truncation")

    # 19. Master orchestrator terminal turn/end error projection, bundle sync, and unified CI runner
    sa_retry = read("Vendor/SuperAgent/src/app/retry-health.ts")
    sa_sessions = read("Vendor/SuperAgent/src/app/sessions.ts")
    sa_http = read("Vendor/SuperAgent/src/app/http.ts")
    sa_bundle = read("Vendor/SuperAgent/lib/index.js")
    gateway_py = read("Apps/MacApp/Runtime/superagent_gateway.py")
    check("export interface TurnErrorStatus" in sa_retry and "turnError(" in sa_retry and "clearTurnError(" in sa_retry,
          "Vendor/SuperAgent/src/app/retry-health.ts: must project terminal turn/end errors via TurnErrorStatus")
    check("turnError(" in sa_sessions and "clearTurnError(" in sa_sessions,
          "Vendor/SuperAgent/src/app/sessions.ts: must expose turnError() and clear it on agent/disposed")
    check("orchestratorError" in sa_http and "sessions.turnError(" in sa_http,
          "Vendor/SuperAgent/src/app/http.ts: /orchestrator/api/state must expose orchestratorError from sessions.turnError()")
    check("orchestratorError" in sa_bundle and "clearTurnError" in sa_bundle,
          "Vendor/SuperAgent/lib/index.js: compiled bundle must include orchestratorError projection (rebuild with pnpm --dir Vendor/SuperAgent build)")
    check("def _parse_orchestrator_error(" in gateway_py
          and "def _is_non_retryable_orchestrator_error(" in gateway_py
          and "_orchestrator_error_matches_run(" in gateway_py,
          "superagent_gateway.py: must fast-fail active chat_runs on matching non-retryable orchestratorError instead of 240s idle retry")
    for violation in _find_agent_runtime_test_runner_violations(ROOT):
        FAILURES.append(f"AgentRuntime CI runner hygiene: {violation}")

    # 20. Cross-source first-principles Today blindspot ('留意') contract & general Action Disclosure contract
    mb_py = read("Apps/MacApp/Context/morning_briefing.py")
    mr_py = read("Apps/MacApp/Context/memory_review.py")
    sa_rt = read("Apps/MacApp/Runtime/superagent_runtime.py")
    deliver_briefing_fn = _extract_python_function(
        gateway_py, "_deliver_morning_briefing", class_name="SuperAgentGateway"
    ) or ""
    check("0–5 条" in mb_py
          and "## 留意" in mb_py
          and "不再输出 `## 状态与节律`、`## 今日焦点与必办` 或 `## 卡片：`" in mb_py
          and "## 今日焦点与必办\\n" not in mb_py
          and "## 卡片：<简短行动标题" not in mb_py
          and "无论来自哪一个外部渠道" in mb_py
          and '"mind_state": mind_state or None' in mb_py
          and "def has_briefing_items(" in mb_py
          and "不要改写 `BRIEFING.md`" in mr_py
          and '"reasoning_effort": "high"' in deliver_briefing_fn
          and "has_briefing_items(markdown)" in deliver_briefing_fn
          and "get_delivered_briefing_at(day)" in deliver_briefing_fn,
          "morning_briefing.py, memory_review.py & superagent_gateway.py: Today briefing must use strong-thinking first-principles 0-5 item ## 留意 synthesis (with mind_state, calm-day quiet idempotent delivery, Dream ownership separation, and zero legacy ## 状态与节律 / ## 今日焦点与必办 / ## 卡片： blocks)")
    check("行动知会原则" in sa_rt
          and "仅当未对任何用户可见状态或外部对象做变更" in sa_rt
          and "行动知会硬规则（通用，不限工具类型）" in sa_rt,
          "superagent_runtime.py: MOMO_PROMPT_CONFIG must enforce general Action Disclosure across user-visible mutations while preserving [deposited] silent memory updates")

    # 21. Today reading cover OCR filtering/backfill/prefetch & Health/Telemetry poison-pill recovery
    ir_store_swift = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/InterestReadingStore.swift")
    ir_client_swift = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/InterestReadingClient.swift")
    health_sync_swift = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneHealthSync.swift")
    health_reader_swift = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneHealthReader.swift")
    sources_sync_swift = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneSourcesSync.swift")
    check("def _detect_title_card_bytes_vision(" in ir_py
          and "def item_needs_cover_backfill(" in ir_py
          and "check_title_card=False" in ir_py,
          "interest_reading.py: must run server-side Vision OCR title-card filtering and backfill legacy text banners")
    check("item_needs_cover_backfill(it, store.images_dir, allow_ocr=False)" in gateway_py,
          "superagent_gateway.py: _maybe_ensure_today_interest_reading must check item_needs_cover_backfill(..., allow_ocr=False) without blocking the event loop")
    check("bypassDataChannel: true" in ir_client_swift
          and "loadOrClassifyTitleCard(at: fileURL)" in ir_store_swift
          and ir_store_swift.count("prefetchImages(for: items)") >= 3,
          "InterestReadingStore/Client: must bypass WebRTC DataChannel for covers, resume prefetchImages on reconnect/hydration/throttled refresh, and classify Vision OCR before publishing localImageURLs")
    check("where code == 400 || code == 409 || code == 413 || code == 422" in health_sync_swift
          and sources_sync_swift.count("where code == 400 || code == 409 || code == 413 || code == 422") >= 2,
          "PhoneHealthSync.swift & PhoneSourcesSync.swift: Health, PhoneSources, and DeviceTelemetry sync must drop poisoned 400/409/413/422 pending snapshots instead of wedging forever")
    check("func sanitizedProvenance(" in health_reader_swift
          and "func finiteNonNegative(" in health_reader_swift
          and "max: 3 * 86400" in health_reader_swift,
          "PhoneHealthReader.swift: must clamp workout/sleep durations and sanitize provenance/observation bounds before upload")
    for route in ("/context/v1/health", "/momo/v1/briefing/reading/image/"):
        check(f'"{route}"' in diag, f"TailnetDiagnostics.swift: missing route observability for {route}")
        check(f"'{route}'" in access or f'"{route}"' in access, f"access_server.py: missing phone-link.log route observability for {route}")

    # 22. Pre-connection lag elimination & cold-start chat scroll anchoring invariants
    m_record_chat = re.search(r"func recordChat\([\s\S]{0,3500}?\n    \}", diag)
    check(bool(m_record_chat and "queue.sync" not in m_record_chat.group(0) and "queue.async" in m_record_chat.group(0)),
          "TailnetDiagnostics.swift: recordChat must use non-blocking queue.async instead of queue.sync on MainActor")
    check("recordParsedStatus(" in diag and "recordParsedStatus(" in embedded_tailnet,
          "EmbeddedTailnet & TailnetDiagnostics: must pass pre-parsed status summary instead of double-parsing statusJSON")
    check("statusRefreshTask" in embedded_tailnet and "func pollStatusUntil(" in embedded_tailnet,
          "EmbeddedTailnet.swift: must single-flight refreshStatus and share one unified pollStatusUntil helper across readiness/login waits")
    check('"context-meta.json"' in phone_ctx_sync
          and "diskWriter = AtomicJSONDiskWriter()" in phone_ctx_sync
          and "memoryWriter = AtomicJSONDiskWriter()" in phone_ctx_sync,
          "PhoneContextSync.swift: must persist tiny metadata to context-meta.json and write multi-MB caches off MainActor")
    rec_summaries = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneRecordingSummaries.swift")
    check("strippedLegacyWindow" in rec_summaries
          and "rawData.count > 256 * 1024" not in rec_summaries
          and "diskWriter = AtomicJSONDiskWriter()" in rec_summaries,
          "PhoneRecordingSummaries.swift: must only compact legacy terminal windows and write recording-summaries.json off MainActor")
    m_sub_failed = re.search(r"failed:\s*\{\s*\[weak self\] error in[\s\S]{0,1400}?recordConnectionFailure", remote_store)
    check(bool(m_sub_failed and "self.flushPendingPersistence()" not in m_sub_failed.group(0)),
          "RemoteTaskStore.swift: ConversationSubscription failure callback must not call blocking flushPendingPersistence() mid-typing")
    check("localBridgesSnapshot" in remote_store,
          "RemoteTaskStore.swift: applyConversationSnapshot must preserve olderMessagesBefore when local history bridges contiguously")
    check("guard agent.connectionManager.state == .ready else { return }" in phone_remote_view,
          "PhoneRemoteView.swift: chat .task must wait until connectionManager.state == .ready before firing ancillary refreshes")
    chat_js = read("Apps/iPhoneApp/Features/Assistant/Rendering/Web/chat.js")
    chat_renderer = read("Apps/ClientUI/ChatRendererView.swift")
    check("function armEntryGuard(" in chat_js and "function applyEntryGuardNow(" in chat_js and "syncEntryScroll" in chat_js,
          "chat.js: must guard cold-start entry scroll placement against non-user stale scrollY=0 events and sync native scrollView")
    native_chat_surface = read("Apps/ClientUI/NativeChatSurface.swift")
    check("nativeEntryPlaced = false" in chat_renderer and "sentScroll = nil" in chat_renderer and "applyEntryPlacementIfNeeded(" in native_chat_surface and "detectPrependAnchor(" in native_chat_surface,
          "ChatRendererView.swift & NativeChatSurface.swift: must reset macOS recovery state and place iOS native entry & prepend anchors cleanly")
    recovery_view = read("Apps/ClientUI/RemoteTaskRecoveryView.swift")
    personal_brand = read("Apps/ClientUI/PersonalAgentBrand.swift")
    phone_root = read("Apps/iPhoneApp/Bootstrap/PhoneRootView.swift")
    check("var isConnecting: Bool = false" in recovery_view
          and "var suppressCalmConnectingBanner: Bool = false" in recovery_view
          and "var showsActionableBanner: Bool" in recovery_view
          and "suppressCalmConnectingBanner: true" in phone_remote_view
          and "private struct RemoteIdentityHeader: View" in phone_remote_view
          and '"正在连接 Mac"' not in phone_remote_view
          and "ConnectingHeaderSublabel" not in phone_remote_view
          and "PhoneTabConnectingOverlay" not in phone_root
          and "private struct ConnectingOrbitRing: View" in personal_brand
          and "private struct WordmarkShimmerSweep: View" in personal_brand
          and "case present, listening, thinking, working, speaking, settled, concerned, greeting, connecting" in personal_brand,
          "Mac-as-Backend UI contract: Chat & Local-First tabs must stay calm without transient '正在连接 Mac'/'正在连接中' overlays while keeping actionable outage recovery in RemoteTaskRecoveryView")
    check("openWithHedge(" in embedded_tailnet
          and "resumeForForeground(" in phone_remote
          and "!Task.isCancelled && AgentTransportFailure.isCancelled(mapped)" in embedded_tailnet
          and "!Task.isCancelled && AgentTransportFailure.isCancelled(error)" in phone_remote,
          "EmbeddedTailnet & PhoneRemoteAgent: must use non-blocking resumeForForeground + unified optimistic wake/idle hedge and remap uncancelled internal CancellationError to link loss")
    check("defaultMaxRetryBackoff: TimeInterval = 20.0" in conn_mgr
          and "func wakeIfBackedOff()" in conn_mgr
          and "wakeIfBackedOff()" in phone_remote_view
          and "wakeIfBackedOff()" in phone_root,
          "PhoneMacConnectionManager & views: must bound foreground retry backoff at 20s and wake immediately on explicit user send")
    archive_sqlite = read("Packages/MoMoAgentKit/Sources/MoMoArchive/SQLite.swift")
    archive_reconcile = read("Packages/MoMoAgentKit/Sources/MoMoArchive/Reconciliation.swift")
    phone_receive = read("Apps/iPhoneApp/Application/Receiving/PhoneReceiveCoordinator.swift")
    check("reconcile_requests_response_id ON reconcile_requests(response_id)" in archive_sqlite
          and "sessions_source_deleted ON sessions(source_device, deleted, id)" in archive_sqlite
          and "receipt_outbox_sent_chunk ON receipt_outbox(sent, chunk_id)" in archive_sqlite
          and "mac_audio_uploads_uploaded ON mac_audio_uploads(upload_state, uploaded_at DESC, chunk_id)" in archive_sqlite
          and "func pruneExcessReconcileRequests(" in archive_sqlite
          and "func pendingReconcileResponseCount(" in archive_reconcile
          and "archive.pendingReconcileResponseCount(" in phone_receive
          and "reclaimFreelistStorage()" in phone_runtime,
          "MoMoArchive & PhoneReceiveCoordinator: must index reconcile_requests(response_id) and mac_audio_uploads_uploaded, prune stale reconcile rows, use index-only pendingReconcileResponseCount in recovery, and reclaim freelist pages")

    # 23. Full-stack iOS performance hygiene (history compaction, skip-unchanged diagnostics, upload query memoization, idle push backoff, off-MainActor disk writes, leaf SwiftUI isolation)
    sync_diag = read("Packages/MoMoAgentKit/Sources/MoMoArchive/ArchiveSyncDiagnostic.swift")
    mac_upload_store = read("Packages/MoMoAgentKit/Sources/MoMoArchive/MacAudioUploadStore.swift")
    phone_notifications = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneNotifications.swift")
    check("compactTranscriptHistoryBatch(" in phone_runtime
          and "reclaimCompactedTranscriptStorage(fullVacuum: false)" in phone_runtime
          and "await refresh(reconcileFiles: false)" in phone_runtime,
          "PhoneRuntime.swift: must compact legacy transcript_versions in bounded maintenance batches and avoid cold-start full-archive file scans")
    check("skipIfUnchanged: Bool = false" in sync_diag
          and "syncDiagnosticRevision" in archive_sqlite
          and "skipIfUnchanged:" in phone_receive,
          "ArchiveSyncDiagnostic & PhoneReceiveCoordinator: must skip rewriting sync-receive-diagnostic.json when archive state is unchanged")
    check("macUploadRevision" in archive_sqlite
          and "cachedMacAudioUploadCounts" in mac_upload_store
          and "cachedUnsettledMacAudioEmpty" in mac_upload_store
          and "anchors.last(where:" not in mac_upload_store
          and "(self.pendingCount > 0 || self.failedCount > 0)" in uploader,
          "MacAudioUploadStore & AudioUploadCoordinator: must memoize upload counts/unsettled-empty by revision, binary-search transcript anchors, and skip idle pendingMacAudioUploads polls")
    check("private var foregroundPollInterval: Duration" in phone_notifications
          and ".seconds(300)" in phone_notifications
          and _phone_notifications_open_restores_final_target(phone_notifications),
          "PhoneNotifications.swift: must relax settled foreground push polling to 300s and call restoreTarget() for kind == \"final\" taps too")
    check("private actor HealthDiskWriter" in health_sync_swift
          and sources_sync_swift.count("diskWriter = AtomicJSONDiskWriter()") >= 2
          and "voiceprintCacheWriter = AtomicJSONDiskWriter()" in phone_remote,
          "PhoneHealthSync, PhoneSourcesSync & PhoneRemoteAgent: must encode and write JSON state caches off MainActor")
    check("private struct RemoteWatchBadgeHost: View" in phone_remote_view
          and "private struct PhoneTodayTabHost: View" in phone_root
          and "private struct PhoneTabBarEdgeTouchOverlay: UIViewRepresentable" in phone_root,
          "PhoneRootView & PhoneRemoteView: must isolate watchStatus and memories into leaf hosts and cover floating TabBar edge margins")

    # 24. Unified DSH forked/isolated recursive Dream Agent (minimal harness, read-only recursive subagents, newest-first time-windowed tools, voiceprint auto-linking)
    context_store_py = read("Apps/MacApp/Context/context_store.py")
    connectors_py = read("Apps/MacApp/Context/connectors.py")
    memory_review_py = read("Apps/MacApp/Context/memory_review.py")
    daily_review_py = read("Apps/MacApp/Context/daily_review.py")
    transcript_ingestion_py = read("Apps/MacApp/Context/transcript_ingestion.py")
    gateway_py = read("Apps/MacApp/Runtime/superagent_gateway.py")
    sa_sessions_ts = read("Vendor/SuperAgent/src/app/sessions.ts")
    sa_http_ts = read("Vendor/SuperAgent/src/app/http.ts")
    sa_pim_ts = read("Vendor/SuperAgent/src/app/tools/momo-pim.ts")
    check("def list_sources_in_window(" in context_store_py and "def parse_time_bound(" in context_store_py,
          "context_store.py: must provide newest-first time-windowed list_sources_in_window with parse_time_bound")
    check("def list_connector_activity_in_window(" in connectors_py,
          "connectors.py: must provide time-windowed/sender-filtered list_connector_activity_in_window")
    check("def people_context(" in memory_review_py
          and "def auto_link_voiceprint_memory_file(" in memory_review_py
          and "subagent" in memory_review_py,
          "memory_review.py: must provide minimal factual people_context, voiceprint auto-link, and recursive subagent guidance")
    check('"window_start": window_start' in daily_review_py
          and 'if not evidence["has_more_batches"]:' in daily_review_py
          and "def _build_recording_window_pointer(" in daily_review_py,
          "daily_review.py: must persist review window, condense large recordings into lightweight recording_window_pointer, and attach final_synthesis_context on single-batch Dreams")
    check('speaker_role != "unattributed"' in transcript_ingestion_py,
          "transcript_ingestion.py: anonymous speaker cluster renumbering must not invalidate already-reviewed span hashes")
    check("def _call_dsh_memory_review(" in gateway_py
          and "def _run_memory_tool_op(" in gateway_py
          and "_MEMORY_READ_OPS" in gateway_py
          and "memory_session_id" in gateway_py
          and "auto_link_voiceprint_memory_file(" in gateway_py,
          "superagent_gateway.py: must route live Dream into DSH memory sessions, unify memory tool dispatch, enforce read-only subagent boundary, and auto-link voiceprints")
    check("export const isMemorySession" in sa_sessions_ts
          and "async runMemoryReview(" in sa_sessions_ts
          and "momoMemorySessionTools(parent, true)" in sa_sessions_ts
          and "'POST memory-review':" in sa_http_ts
          and "export function momoMemorySessionTools(" in sa_pim_ts,
          "Vendor/SuperAgent: must expose isolated DSH memory-review session with read-only recursive subagents and no host shell/PIM side effects")

    # 25. Orchestrator prefix-cache preservation, tail momo-memory context, and router pruner isolation (#259)
    m_policy_sec = re.search(
        r"systemPrompt\.section\(\{\s*name:\s*'dsh-superagent-policy'[\s\S]{0,1200}?\}\)",
        sa_sessions,
    )
    check(
        bool(
            m_policy_sec
            and "momoMemoryPromptBlock" not in m_policy_sec.group(0)
            and "BRIEFING.md" not in m_policy_sec.group(0)
        ),
        "Vendor/SuperAgent/src/app/sessions.ts: surface-0 dsh-superagent-policy section must not embed dynamic momoMemoryPromptBlock or BRIEFING.md",
    )
    check(
        bool(
            re.search(
                r"systemPrompt\.context\(\{\s*name:\s*'momo-memory'[\s\S]{0,300}?momoMemoryPromptBlock\(\{\s*includeBriefing:\s*!master\s*\}\)",
                sa_sessions,
            )
        ),
        "Vendor/SuperAgent/src/app/sessions.ts: dynamic momo-memory must be injected via tail systemPrompt.context with includeBriefing: !master",
    )
    cordis_patch = read("Vendor/SuperAgent/cordis.patch.yml")
    router_idx = cordis_patch.find("id: dsh-superagent-router-preset")
    router_block = cordis_patch[router_idx:] if router_idx != -1 else ""
    check(
        router_idx != -1
        and "toolResultPruner: true" in router_block
        and "dsh-compaction-tool-result-pruner" not in router_block
        and "retainTokens:" not in router_block,
        "Vendor/SuperAgent/cordis.patch.yml: dsh-superagent-router-preset must isolate toolResultPruner: true, omit tool-result-pruner, and avoid hardcoding retainTokens",
    )

    # 26. Connecting-state tab-switch & keyboard responsiveness + anti-storm invariants
    brand_swift = read("Apps/ClientUI/PersonalAgentBrand.swift")
    orbit_idx = brand_swift.find("private struct ConnectingOrbitRing:")
    orbit_block = brand_swift[orbit_idx:] if orbit_idx != -1 else ""
    check(
        orbit_idx != -1
        and "if visible {" in orbit_block
        and "ConnectingOrbitLayerView(" in orbit_block
        and 'CABasicAnimation(keyPath: "transform.rotation.z")' in orbit_block,
        "PersonalAgentBrand.swift: ConnectingOrbitRing must mount only if visible and drive iOS orbit rotation on Render Server via CABasicAnimation",
    )
    shimmer_idx = brand_swift.find("private struct WordmarkShimmerSweep:")
    shimmer_block = brand_swift[shimmer_idx:orbit_idx] if (shimmer_idx != -1 and orbit_idx > shimmer_idx) else ""
    check(
        shimmer_idx != -1
        and "WordmarkShimmerLayerView(" in shimmer_block
        and 'CABasicAnimation(keyPath: "transform.translation.x")' in shimmer_block,
        "PersonalAgentBrand.swift: WordmarkShimmerSweep must drive iOS shimmer sweep on Render Server via CABasicAnimation",
    )

    context_sync_swift = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneContextSync.swift")
    check(
        "private(set) var cachedFallbackBriefing: DreamBriefingDocument?" in context_sync_swift
        and "cachedFallbackBriefing = resolved" in context_sync_swift,
        "PhoneContextSync.swift: must precompute cachedFallbackBriefing off SwiftUI body inside setMemories",
    )

    remote_view_swift = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneRemoteView.swift")
    check(
        "private struct PhoneTaskRecoveryHost:" in remote_view_swift
        and "PersonalAgentSlot(size: size, active: active" in remote_view_swift
        and "PersonalAgentSlot(size: size, active: true" not in remote_view_swift
        and "RemoteWatchBadgeHost(active: active" in remote_view_swift
        and "agent.context?.cachedFallbackBriefing" in remote_view_swift
        and "DreamBriefingDocument.resolve(" not in remote_view_swift
        and "ConnectingHeaderSublabel" not in remote_view_swift
        and ".scrollDismissesKeyboard(.interactively)" not in remote_view_swift
        and "PhoneConversationViewportObserver(" in remote_view_swift,
        "PhoneRemoteView.swift: must isolate PhoneTaskRecoveryHost, gate avatar/watch activity on active, keep header free of transient connecting overlays, isolate viewport geometry observer, and avoid competing .scrollDismissesKeyboard(.interactively)",
    )

    # 27. iOS keyboard expand/collapse & 3rd-party IME stability invariants
    chat_renderer_swift = read("Apps/ClientUI/ChatRendererView.swift")
    dismiss_idx = native_chat_surface.find("func dismissKeyboardOnDrag(")
    dismiss_block = native_chat_surface[dismiss_idx:dismiss_idx + 1200] if dismiss_idx != -1 else ""
    check(
        "collectionView.keyboardDismissMode = .none" in native_chat_surface
        and "keyboardDismissMode = .interactive" not in native_chat_surface
        and "didDismissKeyboardForCurrentDrag" in dismiss_block
        and "case .changed:" in dismiss_block
        and "resignFirstResponder" in dismiss_block
        and "lastAppliedDark" in native_chat_surface
        and "bouncesZoom = false" in native_chat_surface
        and "pinchGestureRecognizer?.isEnabled = false" in native_chat_surface,
        "NativeChatSurface.swift: must keep collectionView.keyboardDismissMode = .none, lock zoom off, use single-shot .changed-only resignFirstResponder in dismissKeyboardOnDrag, and diff-guard appearance via lastAppliedDark",
    )
    composer_surface_swift = read("Apps/ClientUI/ComposerSurface.swift")
    client_controls_swift = read("Apps/ClientUI/ClientControls.swift")
    check(
        "func handleFocusChange(" in composer_surface_swift
        and "controller?.handleFocusChange(" in composer_surface_swift
        and "@State private var nativeFocused" not in client_controls_swift
        and "@State private var focusComposeTask" not in client_controls_swift,
        "ComposerSurface & ClientControls: must own focus/scroll timer in NativeComposerController without mutating SwiftUI @State during textViewDidBeginEditing/EndEditing",
    )

    root_view_swift = read("Apps/iPhoneApp/Bootstrap/PhoneRootView.swift")
    check(
        "PhoneTabConnectingOverlay" not in root_view_swift
        and "agent.context?.cachedFallbackBriefing" in root_view_swift
        and root_view_swift.count("allowsAutoRefresh:") >= 2
        and "!isKeyboardVisible" in root_view_swift,
        "PhoneRootView.swift: must omit transient PhoneTabConnectingOverlay, reuse cachedFallbackBriefing, pass allowsAutoRefresh to Today/Memory, and yield tab-bar edge overlay when keyboard is visible",
    )

    today_view_swift = read("Apps/ClientUI/TodayMagazineView.swift")
    check(
        "var allowsAutoRefresh: () -> Bool = { true }" in today_view_swift
        and ".task {\n            guard allowsAutoRefresh() else { return }" in today_view_swift,
        "TodayMagazineView.swift: .task auto-refresh must be gated by allowsAutoRefresh()",
    )

    memory_view_swift = read("Apps/iPhoneApp/Features/RemoteAgent/RemoteMemoryView.swift")
    check(
        "var allowsAutoRefresh: () -> Bool = { true }" in memory_view_swift
        and ".task {\n            guard allowsAutoRefresh() else { return }" in memory_view_swift
        and ".scrollDismissesKeyboard(.interactively)" not in memory_view_swift,
        "RemoteMemoryView.swift: .task auto-refresh must be gated by allowsAutoRefresh() and avoid .scrollDismissesKeyboard(.interactively)",
    )

    runtime_swift = read("Apps/iPhoneApp/Bootstrap/PhoneRuntime.swift")
    check(
        runtime_swift.count("remoteAgent.connectionManager.permitsForegroundTransfers") >= 3
        and runtime_swift.count("self.remoteAgent.connectionManager.permitsForegroundTransfers") >= 2,
        "PhoneRuntime.swift: must gate foreground syncRemoteTranscriptsFromMac / lifeIllustrations behind permitsForegroundTransfers",
    )

    avatar_html = read("Apps/iPhoneApp/Features/Assistant/Rendering/Web/agent-avatar.html")
    check(
        "actor.setLowPower(appearance.lowPower || expression === 'connecting');" in avatar_html,
        "agent-avatar.html: must enable low-power 15fps breathing cadence when expression === 'connecting'",
    )

    remote_task_store = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/RemoteTaskStore.swift")
    check(
        "final class CoalescedJSONWriter" in coalesced_writer
        and "CoalescedJSONWriter(" in remote_task_store
        and 'appendingPathExtension("draft")' in remote_task_store
        and "persistDraftInBackground()" in remote_task_store
        and "private func resolveTaskActivity()" in remote_task_store
        and "public private(set) var isEmpty" in remote_task_store,
        "RemoteTaskStore.swift: must persist typing drafts via tiny CoalescedJSONWriter draft sidecar (not multi-MB tasks.json), cache O(N) waitingForReply/hasActiveTask, and store isEmpty",
    )

    phone_remote_view = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneRemoteView.swift")
    check(
        "private struct PhoneTasksHeaderButton: View" in phone_remote_view
        and "let avatarActive = active && !editingState.isEditing" in phone_remote_view,
        "PhoneRemoteView.swift: must isolate PhoneTasksHeaderButton from PhoneRemoteView and pause Avatar WKWebView while ComposerEditingState.isEditing",
    )

    chat_renderer = read("Apps/ClientUI/ChatRendererView.swift")
    check(
        "let payloadRenderChanged = sent.map { !payload.isSameSessionRenderEquivalent(to: $0) } ?? true" in chat_renderer
        and "let needsFullPayload = (tailPatch == nil && payloadRenderChanged)" in chat_renderer,
        "ChatRendererView.swift: scrollRequest updates must check isSameSessionRenderEquivalent before triggering full JSON payload re-encode",
    )

    chat_js = read("Apps/iPhoneApp/Features/Assistant/Rendering/Web/chat.js")
    check(
        "function handleViewportResize()" in chat_js and "syncBubbleRegions(140)" in chat_js,
        "chat.js: must coalesce bubble-region IPC on viewport/keyboard resize instead of posting every animation frame",
    )

    archive_sqlite = read("Packages/MoMoAgentKit/Sources/MoMoArchive/SQLite.swift")
    mac_audio_store = read("Packages/MoMoAgentKit/Sources/MoMoArchive/MacAudioUploadStore.swift")
    check(
        "transcription_jobs_incomplete" in archive_sqlite
        and "mac_audio_uploads_actionable" in archive_sqlite
        and "WITH candidates(chunk_id) AS MATERIALIZED" in mac_audio_store
        and "CROSS JOIN chunks c ON c.id = cand.chunk_id" in mac_audio_store
        and "FROM transcription_jobs j" in mac_audio_store,
        "SQLite.swift / MacAudioUploadStore.swift: must maintain partial indexes and CROSS JOIN index-driven upload queries without scanning 40k+ completed chunks",
    )

    rec_summaries = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneRecordingSummaries.swift")
    check(
        "archive.timelineRevisionToken()" in rec_summaries
        and "idlePollStreak" in rec_summaries,
        "PhoneRecordingSummaries.swift: must gate validTimelineSummaryRevisions behind timelineRevisionToken() and apply adaptive poll backoff",
    )

    # 27. Watch recording continuity & reconciliation receipt-hold anti-storm invariants
    watch_audio_swift = read("Apps/WatchApp/Platform/WatchAudioSession.swift")
    occupied_idx = watch_audio_swift.find("static func microphoneIsOccupied(")
    occupied_block = watch_audio_swift[occupied_idx:occupied_idx + 500] if occupied_idx != -1 else ""
    check(
        occupied_idx != -1
        and ".insufficientPriority" in occupied_block
        and ".cannotInterruptOthers" in occupied_block
        and ".siriIsRecording" in occupied_block
        and ".isBusy" in occupied_block,
        "WatchAudioSession.swift: microphoneIsOccupied must include cannotInterruptOthers/siriIsRecording/isBusy alongside insufficientPriority",
    )

    watch_runtime_swift = read("Apps/WatchApp/Application/WatchRuntime.swift")
    recover_idx = watch_runtime_swift.find("private func recoverCapture(")
    recover_end = watch_runtime_swift.find("\n    private func ", recover_idx + 1) if recover_idx != -1 else -1
    recover_block = (
        watch_runtime_swift[recover_idx:recover_end]
        if recover_idx != -1 and recover_end != -1
        else (watch_runtime_swift[recover_idx:recover_idx + 2400] if recover_idx != -1 else "")
    )
    check(
        "preferImmediate: true" in watch_runtime_swift
        and recover_idx != -1
        and "continuitySession.ensureActive()" in recover_block,
        "WatchRuntime.swift: interruptionEnded must seize immediate recovery window and recoverCapture must ensure WatchContinuitySession is active",
    )

    reconcile_swift = read("Packages/MoMoAgentKit/Sources/MoMoRecording/Ledger/RecordingReconciliation.swift")
    recording_store_swift = read("Packages/MoMoAgentKit/Sources/MoMoRecording/Ledger/RecordingStore.swift")
    recording_db_swift = read("Packages/MoMoAgentKit/Sources/MoMoRecording/Ledger/RecordingDatabase.swift")
    expired_idx = reconcile_swift.find("case .expired:")
    expired_block = reconcile_swift[expired_idx:expired_idx + 400] if expired_idx != -1 else ""
    check(
        expired_idx != -1
        and "if chunk.state == .removed { continue }" in expired_block
        and "state NOT IN ('acknowledged','removed','deleted')" in reconcile_swift
        and "reconciliation_receipt_holds" not in reconcile_swift
        and "receiptNeedsReconciliation" not in recording_store_swift,
        "RecordingReconciliation.swift / RecordingStore.swift: reconciliation must stay strictly pending-only, treat removed chunks as terminal, and never re-introduce circular receipt holds",
    )

    # 28. iOS tab-switch WebKit IPC, Today toolbar/pager isolation, and Library O(1) illustration lookup invariants
    check(
        "final class TabSwitchPreservingWebContainer<" in brand_swift
        and "tabContainerView.insertSubview(webView, at: 0)" in brand_swift
        and "isFraudulentWebsiteWarningEnabled = false" in brand_swift
        and "decidePolicyFor action: WKNavigationAction) async ->" not in brand_swift,
        "PersonalAgentBrand.swift: must wrap iOS WKWebView in TabSwitchPreservingWebContainer scoped to UITabBarController.view, disable SafeBrowsing for local files, and avoid async decidePolicyFor",
    )
    check(
        "NativeChatSurface(" in chat_renderer_swift
        and "WKWebView" not in native_chat_surface
        and "isFraudulentWebsiteWarningEnabled = false" in chat_renderer_swift,
        "ChatRendererView.swift & NativeChatSurface.swift: iOS chat must render natively without WKWebView and macOS WKWebView must disable SafeBrowsing for local files",
    )
    interest_store_swift = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/InterestReadingStore.swift")
    check(
        "public private(set) var editionSummaryByDay: [String: TodayEditionSummary]" in interest_store_swift
        and "if currentEdition != resolved" in interest_store_swift
        and "availableDays != nextAvailableDays" in interest_store_swift,
        "InterestReadingStore.swift: must maintain O(1) editionSummaryByDay index and diff-guard @Observable writes in applyEdition",
    )
    check(
        "private struct TodayEditionSwitcherBar: View" in today_view_swift
        and "private struct TodayRefreshMenuButton: View" in today_view_swift
        and "store.editionSummaryByDay" in today_view_swift
        and "var isTabSelected: Bool = true" in today_view_swift
        and "syncPagerToActiveDayIfNeeded" in today_view_swift
        and "private var summaryByDay:" not in today_view_swift,
        "TodayMagazineView.swift: must isolate TodayEditionSwitcherBar/TodayRefreshMenuButton toolbar leaves, use O(1) editionSummaryByDay, and gate horizontal pager scrollTo behind isTabSelected + alignment",
    )
    interest_views_swift = read("Apps/ClientUI/InterestReadingViews.swift")
    check(
        "private struct InterestReadingRefreshButton: View" in interest_views_swift
        and "self.isRefreshing = store.isRefreshing" not in interest_views_swift,
        "InterestReadingViews.swift: must isolate store.isRefreshing into leaf InterestReadingRefreshButton",
    )
    library_view_swift = read("Apps/iPhoneApp/Features/Library/LibraryView.swift")
    check(
        "illustrations.readyItems(forDay: dayKey(day))" in library_view_swift
        and "(illustrations?.items ?? []).filter" not in library_view_swift
        and "var isTabSelected: Bool = true" in library_view_swift
        and "syncPagerToSelectedDayIfNeeded" in library_view_swift,
        "LibraryView.swift: must use O(1) illustrations.readyItems(forDay:) and gate horizontal pager scrollTo behind isTabSelected + alignment",
    )
    check(
        "isTabSelected: selectedTab == .today" in root_view_swift
        and "isTabSelected: selectedTab == .transcripts" in root_view_swift,
        "PhoneRootView.swift: must pass isTabSelected to Today and Transcripts tabs",
    )

    # 29. Watch battery endurance & Fitness-ring-safe CoreLocation continuity (no HKWorkoutSession),
    #     Today vertical scroll smoothness, and Mac Home DERP silent brownout auto-recovery invariants
    def strip_swift_comments(source: str) -> str:
        return re.sub(r"/\*.*?\*/|//[^\n]*", "", source, flags=re.S)

    watch_continuity_swift = read("Apps/WatchApp/Platform/WatchContinuitySession.swift")
    watch_continuity_code = strip_swift_comments(watch_continuity_swift)
    watch_app_code = "\n".join(
        strip_swift_comments(path.read_text(encoding="utf-8"))
        for path in sorted((ROOT / "Apps/WatchApp").rglob("*.swift"))
    )
    watch_info_plist = read("Apps/WatchApp/Resources/Info.plist")
    iphone_info_plist = read("Apps/iPhoneApp/Resources/Info.plist")
    iphone_entitlements = read("Apps/iPhoneApp/Resources/MoMoAgent.entitlements")
    iphone_health_reader = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneHealthReader.swift")
    watch_entitlements = read("Apps/WatchApp/Resources/MoMoAgentWatch.entitlements")
    project_yml = read("project.yml")
    iphone_target_start = project_yml.find("  MoMoAgent:\n")
    watch_target_start = project_yml.find("  MoMoAgentWatch:\n")
    watch_target_end = project_yml.find("  MoMoAgentWatchWidget:\n", watch_target_start) if watch_target_start != -1 else -1
    iphone_target_yml = (
        project_yml[iphone_target_start:watch_target_start]
        if iphone_target_start != -1 and watch_target_start != -1
        else ""
    )
    watch_target_yml = (
        project_yml[watch_target_start:watch_target_end]
        if watch_target_start != -1 and watch_target_end != -1
        else ""
    )
    watch_bg_modes_match = re.search(
        r"UIBackgroundModes:\s*(?:\[(?P<inline>[^\]]+)\]|(?P<block>(?:\n\s*-\s*[^\n]+)+))",
        watch_target_yml,
    )
    watch_bg_modes_text = (
        (watch_bg_modes_match.group("inline") or watch_bg_modes_match.group("block") or "")
        if watch_bg_modes_match
        else ""
    )
    iphone_has_healthkit = "com.apple.developer.healthkit" in iphone_entitlements
    check(
        "import HealthKit" not in watch_app_code
        and "HKWorkoutSession" not in watch_app_code
        and "associatedWorkoutBuilder(" not in watch_app_code
        and "HKLiveWorkoutDataSource(" not in watch_app_code
        and "import CoreLocation" in watch_continuity_code
        and "CLBackgroundActivitySession(" in watch_continuity_code
        and "session.diagnostics" in watch_continuity_code
        and "kCLLocationAccuracyThreeKilometers" in watch_continuity_code
        and "allowsBackgroundLocationUpdates = true" in watch_continuity_code
        and "manager.requestWhenInUseAuthorization()" in watch_continuity_code
        and "backend.requestWhenInUseAuthorization()" in watch_continuity_code
        and "workout-processing" not in watch_info_plist
        and "NSHealthShareUsageDescription" not in watch_info_plist
        and "NSHealthUpdateUsageDescription" not in watch_info_plist
        and "<string>audio</string>" in watch_info_plist
        and "<string>location</string>" in watch_info_plist
        and "NSLocationWhenInUseUsageDescription" in watch_info_plist
        and "com.apple.developer.healthkit" not in watch_entitlements
        and watch_target_yml != ""
        and "workout-processing" not in watch_target_yml
        and "HealthKit.framework" not in watch_target_yml
        and "com.apple.developer.healthkit" not in watch_target_yml
        and "NSHealthShareUsageDescription" not in watch_target_yml
        and "NSHealthUpdateUsageDescription" not in watch_target_yml
        and iphone_target_yml != ""
        and (
            not iphone_has_healthkit
            or (
                "NSHealthUpdateUsageDescription" in iphone_info_plist
                and "NSHealthUpdateUsageDescription" in iphone_target_yml
                and "requestAuthorization(toShare: [], read:" in iphone_health_reader
            )
        )
        and "audio" in watch_bg_modes_text
        and "location" in watch_bg_modes_text,
        "WatchContinuitySession / Watch & iPhone config: Watch must use low-power CoreLocation continuity without HealthKit/workout-processing (Issue #343), while iPhone with com.apple.developer.healthkit must stay read-only (toShare: []) yet keep NSHealthUpdateUsageDescription for App Store Connect ITMS-90683 validation",
    )
    check(
        "history_audit_cursor" not in reconcile_swift
        and "allowHistoricalAudit" not in reconcile_swift
        and "retentionInterval: TimeInterval = 86_400" in reconcile_swift
        and "func compactStorageIfNeeded(" in reconcile_swift
        and "if admitted > maxRowID" in reconcile_swift
        and "PRAGMA auto_vacuum = INCREMENTAL" in recording_db_swift
        and "PRAGMA incremental_vacuum(" in reconcile_swift
        and "SELECT r.rowid,r.application FROM receipts r\n                JOIN chunks c ON c.id=r.chunk_id" in recording_store_swift,
        "RecordingReconciliation.swift / RecordingStore.swift / RecordingDatabase.swift: must eliminate full-history removed-chunk audits, join chunks in receipt outbox queries, tighten retention to 24h, clamp audio_batch across VACUUM, and enable incremental SQLite compaction",
    )
    admit_idx = watch_runtime_swift.find("private func admitAudioBatch(")
    admit_end = watch_runtime_swift.find("private func submitFileBatch(", admit_idx) if admit_idx != -1 else -1
    admit_block = watch_runtime_swift[admit_idx:admit_end] if admit_idx != -1 and admit_end != -1 else ""
    sealed_idx = watch_runtime_swift.find("if hasSealedChunk {")
    sealed_block = watch_runtime_swift[sealed_idx:sealed_idx + 300] if sealed_idx != -1 else ""
    compact_idx = watch_runtime_swift.find("store.compactStorageIfNeeded()")
    compact_context = watch_runtime_swift[max(0, compact_idx - 350):compact_idx + 100] if compact_idx != -1 else ""
    check(
        admit_idx != -1
        and "transport.isReachable" not in admit_block
        and "hasLocalSyncEndpoint" not in admit_block
        and "pendingAudioSubmissionTimes.removeAll()" in admit_block
        and "pendingChunkPage(after: previous, through: end, limit: connectivityGrant ? 16 : 64)" in admit_block
        and sealed_idx != -1
        and "requestReconciliation(flushAudio: false)" in sealed_block
        and "requestReconciliation(flushAudio: true)" not in sealed_block
        and "reconciliationGraceInterval" in watch_runtime_swift
        and "pendingAudioSubmissionTimes" in watch_runtime_swift
        and "lastHistoricalAuditPageAt" not in watch_runtime_swift
        and compact_idx != -1
        and "worker == nil" in compact_context
        and "captureState.activity != .recording" in compact_context,
        "WatchRuntime.swift: must preserve 5-minute unattended battery batching (hasSealedChunk flushAudio: false), guard periodic reconcileRequest with per-chunk submission grace timestamps, eliminate historical audit polling, and run SQLite compaction strictly while capture is idle",
    )
    wc_transport_swift = (ROOT / "Packages/MoMoAgentKit/Sources/MoMoLink/WatchConnectivity/WatchConnectivityTransport.swift").read_text()
    watch_status_view_swift = (ROOT / "Apps/iPhoneApp/Features/Library/WatchStatusView.swift").read_text()
    reconcile_section_idx = watch_runtime_swift.find("if linkActivated, !connectivityGrant || !grantSubmitted")
    reconcile_section = watch_runtime_swift[reconcile_section_idx:reconcile_section_idx + 1500] if reconcile_section_idx != -1 else ""
    reconcile_bulk_idx = reconcile_section.find("startLocalBulkSyncIfPossible()")
    reconcile_file_idx = reconcile_section.find("try await submitFileBatch(")
    check(
        "fallbackCandidates" not in watch_runtime_swift
        and "transport.isReachable ? 90 : 300" not in watch_runtime_swift
        and "saveControlPosition(0, kind: .receipt)" not in watch_runtime_swift
        and "WatchTransportPolicy" in watch_runtime_swift
        and "shouldAllowInteractiveReceiptBatch(" in watch_runtime_swift
        and "hasPendingControlMessages(afterSavedPositions: true" in watch_runtime_swift
        and "if localBulkSyncTask == nil {" in reconcile_section
        and reconcile_bulk_idx != -1
        and reconcile_file_idx != -1
        and reconcile_bulk_idx < reconcile_file_idx
        and "statusRequestBudget.reachabilityRestored(" in wc_transport_swift
        and "pendingReceiptBucket(" in wc_transport_swift
        and "guard self.session.activationState == .activated, self.session.isReachable else {" in wc_transport_swift
        and "initialViewing: false, continuousViewing: false" in remote_view_swift
        and "initialViewing: true, continuousViewing: true, intervalSeconds: 5" in watch_status_view_swift,
        "Watch transport power invariants: must enforce single-channel localBulkSync vs BLE transferFile ordering, remove AudioBlock fallbackCandidates overlay, pace unattended reconciliation/receiptApplied with monotonic cursors, bucket phone receipt counts, suppress idle reachability status_request flaps, and avoid continuous viewing:true polling on Chat",
    )
    check(
        "actor VisionTitleCardClassifier" in interest_store_swift
        and "kCGImageSourceThumbnailMaxPixelSize: 512" in interest_store_swift
        and "final class EditionSlot" in interest_store_swift
        and "final class CoverImageSlot" in interest_store_swift
        and "func setVerticalScrolling(" in interest_store_swift,
        "InterestReadingStore.swift: must serialize Vision OCR on <=512px thumbnails, isolate per-day/per-image Observation slots, and pause background prefetch/OCR during vertical scroll",
    )
    check(
        "private struct InterestReadingCardHost: View" in interest_views_swift
        and ".lineLimit(2, reservesSpace: true)" in interest_views_swift
        and ".frame(width: 12, height: 12)" in interest_views_swift,
        "InterestReadingViews.swift: must isolate per-card cover observation, reserve 2-line title space, and fix mini ProgressView frame to prevent mid-scroll height jumps",
    )
    phone_sources_reader = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneSourcesReader.swift")
    check(
        "eventKitQueue" in phone_sources_reader
        and "motionQueue" in phone_sources_reader
        and "to: .main)" not in phone_sources_reader,
        "PhoneSourcesReader.swift: must execute synchronous EventKit calendar reads and CoreMotion queries strictly off MainActor",
    )
    check(
        "HomeDERPHealthPolicy" not in embedded_tailnet
        and "checkHomeDERPHealthOnce" not in embedded_tailnet
        and '"auto-wake-break-derp"' in embedded_tailnet,
        "EmbeddedTailnet.swift: must rely on real tsnet Status.Health instead of an external URLSession HomeDERPHealthPolicy poller",
    )

    # 30. Pure UIKit ChatKeyboardDockedContainer, zero toxic IME watchdogs, off-main Swift 6 callbacks, and WC cancel hygiene
    desktop_kb_swift = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneDesktopKeyboard.swift")
    wc_transport_swift = read("Packages/MoMoAgentKit/Sources/MoMoLink/WatchConnectivity/WatchConnectivityTransport.swift")
    check(
        "final class ChatKeyboardDockedViewController<" in composer_surface_swift
        and "let composerBar: NativeChatComposerBarView" in composer_surface_swift
        and "view.safeAreaLayoutGuide.bottomAnchor" in composer_surface_swift
        and "keyboardWillChangeFrameNotification" in composer_surface_swift
        and "contentHost.safeAreaRegions = [.container]" in composer_surface_swift
        and "override func viewWillDisappear(" in composer_surface_swift
        and "didEnterBackgroundNotification" in composer_surface_swift
        and "final class ComposerHostBridge" in composer_surface_swift
        and '"markedBegin"' in composer_surface_swift
        and '"markedCommit"' in composer_surface_swift
        and "zombieResign" not in composer_surface_swift
        and "watchdogReload" not in composer_surface_swift
        and "reloadInputViews(" not in composer_surface_swift
        and "performBoundedSessionReset" not in composer_surface_swift
        and "focusedTapProbe" not in composer_surface_swift
        and "UIGestureRecognizerDelegate" not in composer_surface_swift,
        "ComposerSurface.swift: must dock pure-UIKit NativeChatComposerBarView directly inside ChatKeyboardDockedViewController, resign cleanly on viewWillDisappear/didEnterBackground, record privacy-safe UITextInput milestones, and never run zombieResign/watchdogReload/reloadInputViews/session-reset/custom tap probes",
    )
    check(
        "ChatKeyboardDockedContainer(\n            store: store,\n            composerController: composerController," in phone_remote_view
        and ".safeAreaInset(edge: .bottom)" not in phone_remote_view,
        "PhoneRemoteView.swift: must host chat transcript + pure-UIKit composer in ChatKeyboardDockedContainer instead of SwiftUI .safeAreaInset(edge: .bottom)",
    )
    phone_remote_agent_swift = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneRemoteAgent.swift")
    check(
        "public func rebindConnection(" in remote_store
        and "existingStore.rebindConnection(" in phone_remote_agent_swift,
        "RemoteTaskStore.swift + PhoneRemoteAgent.swift: route failover/promotion must rebind transport in-place via rebindConnection() instead of destroying/re-decoding RemoteTaskStore on MainActor",
    )
    check(
        "override var canBecomeFirstResponder: Bool { false }" in native_chat_surface
        and "var onDismissKeyboard: (() -> Void)? = nil" in chat_renderer_swift,
        "NativeChatSurface.swift: read-only NativeChatCollectionView must refuse firstResponder and route drag dismissal through targeted onDismissKeyboard",
    )
    check(
        "hasActiveTextInputFirstResponder" in root_view_swift
        and "Tab(String(localized: \"聊天\"), systemImage: \"bubble.left.and.bubble.right\", value: .chat) {\n                // Mount PhoneRemoteView directly" in root_view_swift,
        "PhoneRootView.swift: must mount PhoneRemoteView directly without empty NavigationStack wrapper and yield PhoneTabBarEdgeTouchOverlay whenever any text input is firstResponder",
    )
    check(
        "func setKeyboardActive(" in desktop_kb_swift
        and "didEnterBackgroundNotification" in desktop_kb_swift,
        "PhoneDesktopKeyboard.swift: must defer becomeFirstResponder off SwiftUI updates and resign on background",
    )
    check(
        "nonisolated static func queryMergedMotionRecords(" in phone_sources_reader
        and "private nonisolated static func queryCalendarRecords(" in phone_sources_reader
        and "private nonisolated static func queryRemindersRecords(" in phone_sources_reader
        and "private nonisolated static func writeVisits(" in phone_sources_reader,
        "PhoneSourcesReader.swift: off-main Objective-C callback wrappers (CoreMotion, EventKit, visits disk I/O) must be nonisolated static so Swift 6 never traps on @MainActor executor checks",
    )
    check(
        "Self.cancelQueue.async" in wc_transport_swift,
        "WatchConnectivityTransport.swift: confirmControlDelivery must cancel outstandingUserInfoTransfers off MainActor to avoid 0x8BADF00D watchdog stalls",
    )

    # 31. Mac-as-Backend full refactor invariants: hot-swappable RoutedBackendEndpoint (zero-rebuild route switch),
    #     concurrent plain-text sends, Relay prewarm/reuse, compose prewarm, opt-in SSE domain invalidation,
    #     calm backend UI (zero magic-number suppression patches), plain-text prepareSubmission short-circuit,
    #     and deferred diagnostic persists
    phone_context_sync = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneContextSync.swift")
    rtc_transport_py = read("Apps/MacApp/Access/rtc_transport.py")
    check(
        "public final class RoutedBackendEndpoint" in agent_client
        and "func update(baseURL: URL, transport: (any AgentTransport)?) throws" in agent_client
        and "mainEndpoint.update(baseURL: promoted.baseURL" in phone_remote_agent_swift
        and "private(set) var backendDataClient: AgentClient?" in phone_remote_agent_swift,
        "AgentClient.swift + PhoneRemoteAgent.swift: must hot-swap (baseURL, transport) in-place via RoutedBackendEndpoint without reconstructing ancillary stores on route switch",
    )
    check(
        "defaultShortBackgroundResumeThreshold" not in conn_mgr
        and "PendingOutboxBannerPolicy" not in recovery_view
        and "var showsActionableBanner: Bool" in recovery_view
        and '"正在恢复同步"' not in recovery_view
        and '"正在连接中"' not in recovery_view
        and '"正在恢复连接…"' not in recovery_view,
        "PhoneMacConnectionManager + RemoteTaskRecoveryView: must rely on single-source-of-truth showsActionableBanner without 15s/3s magic-number suppression patches or transient retry/connecting banner strings",
    )
    check(
        "private var inFlightSubmissions: Set<UUID>" in remote_store
        and "private var pendingMessagePosts: [UUID: Task<AgentRun, Error>]" in remote_store
        and "func canSubmitConcurrently(" in remote_store
        and "isSubmitting" not in remote_store,
        "RemoteTaskStore.swift: must allow independent plain-text shared messages to submit concurrently without single-slot isSubmitting head-of-line blocking",
    )
    check(
        "public func markNeedsReset()" in relay_transport
        and "resetSignal" in relay_transport,
        "RelayTransport.swift: must handle stale post-background socket reset internally via synchronous markNeedsReset()",
    )
    check(
        "reusedTransport: (any AgentTransport)? = nil" in phone_remote_agent_swift
        and "relayTransport?.markNeedsReset()" in phone_remote_agent_swift
        and "scheduleDeferredAncillarySync" not in phone_remote_agent_swift,
        "PhoneRemoteAgent.swift: must reuse verified transports, delegate Relay reset to RelayTransport.markNeedsReset(), and drop 3s deferred-ancillary sleep hacks",
    )
    check(
        "def publish_ephemeral(" in conv_events
        and "domain_events=True" in gateway_py
        and 'suffix == "/invalidate"' in gateway_py
        and "def notify_domain_changed(" in ctx
        and "{'after', 'domains'}" in rtc_transport_py
        and "onResourceInvalidated" in remote_store
        and "func handleResourceInvalidated(" in phone_remote_agent_swift,
        "Mac + iOS SSE domain invalidation: must support opt-in domains=1 ephemeral resource.changed wakeups without mutating conversation cursor",
    )
    check(
        "guard hasRecordingAttachments || hasSourceLinks else { return }" in phone_context_sync,
        "PhoneContextSync.swift: prepareSubmission must short-circuit plain-text messages before querying archive or running regex",
    )
    check(
        "try update(id, persistImmediately: false) { $0.deliveryStartedAt = now() }" in remote_store
        and "try update(id, persistImmediately: false) { $0.sourcesPreparedAt = now() }" in remote_store,
        "RemoteTaskStore.swift: diagnostic timestamps deliveryStartedAt/sourcesPreparedAt must piggyback on firstAttemptAt persist instead of writing full tasks.json synchronously",
    )

    # 32. Chat cold-launch & WeType fast-typing decoupling invariants:
    #     - Off-main/lazy hydration for context.json (15+ MB), memories-cache.json, and recording-summaries.json
    #     - Tiny WAL OutboxWriter (`tasks.json.outbox`) on send/submit/SSE instead of synchronous multi-MB tasks.json rewrites
    #     - Chat-first cold start (deferred non-Chat library/ancillary sync storm, 25-row placeholder transcript, deferred Avatar WKWebView)
    #     - WeType 75pt dock-only boot guard + prefix-preserving send clear
    check(
        "deferHeavyDiskLoad: Bool = false" in phone_context_sync
        and "func ensureSourcesHydrated() async throws" in phone_context_sync
        and "func ensureMemoriesHydrated() async" in phone_context_sync
        and "deferHeavyDiskLoad: true" in phone_remote_agent_swift
        and "deferDiskLoad: Bool = false" in rec_summaries
        and "func ensureHydrated() async throws" in rec_summaries,
        "PhoneContextSync + PhoneRecordingSummaries + PhoneRemoteAgent: must defer multi-MB context.json/memories-cache/recording-summaries disk decoding off MainActor on cold launch",
    )
    check(
        "final class CoalescedJSONWriter" in coalesced_writer
        and "CoalescedJSONWriter(" in remote_store
        and "private func persistOutbox(" in remote_store
        and "outboxCursorBlockedGeneration" in remote_store
        and 'appendingPathExtension("outbox")' in remote_store,
        "RemoteTaskStore.swift: must persist send/submit/SSE mutations via tiny CoalescedJSONWriter outbox WAL sidecar with cursor-safety barrier instead of synchronously re-encoding multi-MB tasks.json on MainActor",
    )
    check(
        "func setActiveTabIsChat(_ active: Bool)" in phone_runtime
        and "scheduleDeferredForegroundLibraryWork()" in phone_runtime
        and "TransportPriorityGate" in transport
        and "snapshot.messages.suffix(25)" in chat_renderer
        and "PersonalAgentActorColdMountGate" in brand_swift,
        "Cold-launch Chat isolation: must defer non-Chat Library work, gate background lanes via TransportPriorityGate, slice transient plainTranscript to 25 tail messages, and defer cold Avatar WKWebView mount behind MoMoStill",
    )
    chat_snapshot = read("Apps/ClientUI/ChatRenderSnapshot.swift")
    desktop_views = read("Apps/MacApp/Desktop/DesktopViews.swift")
    chat_html = read("Apps/iPhoneApp/Features/Assistant/Rendering/Web/index.html")
    check(
        "public static let persistedHotTailLimit = 50" in remote_store
        and "public func loadOlderPage(" in remote_store
        and "private static func trimToHotTail(" in remote_store
        and "self.store.page(before=top + 1, limit=50)" in gateway_py
        and "var hasOlderMessages = false" in chat_snapshot
        and "var loadingOlderMessages = false" in chat_snapshot
        and "await store.loadOlderPage()" in phone_remote_view
        and "await store.loadOlderPage()" in desktop_views
        and 'case "loadOlder":' in chat_renderer
        and "function scheduleLoadOlderIfNeeded()" in chat_js
        and 'id="history-loader"' in chat_html,
        "Dots-style end-to-end cursor chat pagination: Mac live_snapshot (50) + RemoteTaskStore hot-tail disk cache (50) + on-demand loadOlderPage() wired into iPhone/Mac ChatRendererView and chat.js (scrollY<=200 debounce + auto-fill + zero-jump anchor + #history-loader)",
    )
    check(
        "isMidDockOnlyKeyboardBoot" in composer_surface_swift
        and "dockBootMaxWait" in composer_surface_swift
        and "isDidSettle" in composer_surface_swift
        and "liveText.hasPrefix(finalText)" in composer_surface_swift
        and "lastHasStoreForAttachmentButton" in composer_surface_swift,
        "ComposerSurface.swift: must hold onCompose/Avatar pause during WeType 75pt dock-only boot (releasing on didShow/didChangeFrame >= 120 or dockBootMaxWait), keep attachment constraint updates idempotent, and preserve trailing text arriving during Send",
    )

    # 33. Horizontal day-pager prepend anti-blank alignment + fresh-install audio restore & gzip invariants
    check(
        "expectedContentWidth" in library_view_swift
        and "page.scrollTo(x: targetX)" in library_view_swift
        and "Task { @MainActor in\n                        syncPagerToSelectedDayIfNeeded()" in library_view_swift
        and "expectedContentWidth" in today_view_swift
        and "scrollPosition.scrollTo(x: targetX)" in today_view_swift,
        "LibraryView & TodayMagazineView: horizontal day pagers must verify contentWidth against days.count, defer geometry sync off-frame, and align via deterministic scrollTo(x:) when earlier days are prepended",
    )
    speech_client_swift = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/SpeechBackendClient.swift")
    check(
        "try? await client.sourceAudioChunks(" not in uploader
        and "fetchRemoteAudioChunksForRestore(" in uploader
        and "macRestoredPlaceholderSessions(" in uploader
        and "upgradeRestoredSessionAudioChunks(" in uploader
        and "public func sourceAudioChunks(sourceID: String, timeout: TimeInterval = 30)" in speech_client_swift
        and "bypassDataChannel: true" in speech_client_swift.split("public func sourceAudioChunks(")[1][:400],
        "AudioUploadCoordinator & SpeechBackendClient: sourceAudioChunks must set explicit timeout + bypassDataChannel, never swallow cancellation/transport failures via try?, and self-heal unverified placeholder sessions",
    )
    check(
        "path == '/context/v1/audio/chunks' and request.method == 'GET'" in access,
        "access_server.py: GET /context/v1/audio/chunks must enable gzip compression so full-day chunk lists stay well below Relay 512 KB cap",
    )

    # 34. Pluggable AGY ACP security invariants & momo_cli.py allow_abbrev=False enforcement
    agy_acp = read("Apps/MacApp/Runtime/backends/agy/acp_client.py")
    m_build_cmd = re.search(r"def _build_command\(self\)\s*->\s*list\[str\]:[\s\S]{0,1600}?\n        return cmd", agy_acp)
    check(
        bool(
            m_build_cmd
            and '"--dangerously-skip-permissions"' in m_build_cmd.group(0)
            and '"--sandbox"' not in m_build_cmd.group(0)
            and '"--disable-telemetry"' in m_build_cmd.group(0)
            and '"--include-default-customizations=false"' in m_build_cmd.group(0)
        ),
        "backends/agy/acp_client.py: _build_command() must support --dangerously-skip-permissions (without --sandbox), --disable-telemetry, and --include-default-customizations=false",
    )
    agy_dir = ROOT / "Apps/MacApp/Runtime/backends/agy"
    for py_file in sorted(agy_dir.glob("*.py")):
        rel = py_file.relative_to(ROOT).as_posix()
        try:
            FAILURES.extend(_find_unsafe_add_dir_violations(py_file.read_text(encoding="utf-8"), rel))
        except SyntaxError as exc:
            FAILURES.append(f"{rel}: syntax error during AST add_dirs invariant check: {exc}")
    agy_policies = read("Apps/MacApp/Runtime/backends/agy/policies.py")
    m_ro_tools = re.search(r"MOMO_MCP_READONLY_TOOLS\s*:\s*frozenset\[str\]\s*=\s*frozenset\(\{[\s\S]*?\}\)", agy_policies)
    check(
        bool(m_ro_tools and "momo_read_daily_evidence" not in m_ro_tools.group(0)),
        "backends/agy/policies.py: MOMO_MCP_READONLY_TOOLS must NOT expose momo_read_daily_evidence (strictly confined to active momo-review-* Dream sessions)",
    )
    try:
        pol_ast = ast.parse(agy_policies, filename="policies.py")
        acp_ast = ast.parse(agy_acp, filename="acp_client.py")
        img_policy_cls = _find_class_ast(pol_ast, "ImageGeneratorOnlyPolicy")
        img_policy_eval = _find_func_ast(pol_ast, "evaluate", class_name="ImageGeneratorOnlyPolicy")
        reexported_in_acp = {
            alias.name
            for n in ast.walk(acp_ast)
            if isinstance(n, ast.ImportFrom) and (n.module or "").endswith("policies")
            for alias in n.names
        }
        check(
            bool(
                img_policy_cls is not None
                and img_policy_eval is not None
                and _ast_has_str_compare(img_policy_eval, "invoke_subagent")
                and _ast_has_str_compare(img_policy_eval, "image-generator")
                and _ast_has_call(img_policy_eval, "_pick_option_id", required_keywords={"allow": True})
                and not _ast_contains_non_docstring_str(img_policy_cls, "allow_always")
                and {"AllowAllPolicy", "DenyAllPolicy", "McpOnlyPolicy", "ImageGeneratorOnlyPolicy"}.issubset(
                    reexported_in_acp
                )
            ),
            "backends/agy/policies.py + acp_client.py: ImageGeneratorOnlyPolicy.evaluate must enforce AST comparisons on 'invoke_subagent' and 'image-generator' via _pick_option_id(allow=True), never select allow_always, and acp_client.py must re-export core policies",
        )
        agy_gateway_src = read("Apps/MacApp/Runtime/backends/agy/gateway.py")
        agy_triage_src = read("Apps/MacApp/Runtime/backends/agy/triage.py")
        agy_oneshot_src = read("Apps/MacApp/Runtime/backends/agy/oneshot.py")
        gw_ast = ast.parse(agy_gateway_src, filename="gateway.py")
        tr_ast = ast.parse(agy_triage_src, filename="triage.py")
        os_ast = ast.parse(agy_oneshot_src, filename="oneshot.py")
        fn_orch_rules = _find_func_ast(tr_ast, "_format_proactive_rules_section")
        fn_orch_prompt = _find_func_ast(tr_ast, "build_proactive_orchestrator_system_prompt")
        tr_worker_run = _find_func_ast(tr_ast, "run_task", class_name="AgyWorkerRunner")
        os_resolve_model = _find_func_ast(os_ast, "_resolve_model", class_name="AgyOneshotRunner")
        gw_mem_snap = _find_func_ast(gw_ast, "_read_memory_snapshot", class_name="AgyGateway")
        gw_mem_snap_parts = _find_func_ast(gw_ast, "_read_memory_snapshot_parts", class_name="AgyGateway")
        gw_proactive_ctx = _find_func_ast(gw_ast, "_build_proactive_context_pack_sync", class_name="AgyGateway")
        gw_run_worker = _find_func_ast(gw_ast, "_run_proactive_worker", class_name="AgyGateway")
        gw_deliver_segmented = _find_func_ast(gw_ast, "_deliver_segmented_reply", class_name="AgyGateway")
        gw_get_proactive = _find_func_ast(gw_ast, "handle_get_proactive", class_name="AgyGateway")
        check(
            bool(
                fn_orch_rules is not None
                and _ast_references_ident(fn_orch_rules, "DEFAULT_PROACTIVE_RULES")
                and fn_orch_prompt is not None
                and _ast_has_call(fn_orch_prompt, "_format_proactive_rules_section")
                and _ast_references_ident(fn_orch_prompt, "MOMO_PROMPT_CONFIG")
                and tr_worker_run is not None
                and _ast_contains_non_docstring_str(tr_worker_run, "DSH_SUPERAGENT_MOMO_SOURCE_ID")
                and _ast_references_ident(tr_worker_run, "MOMO_PROMPT_CONFIG")
                and _ast_has_call(tr_worker_run, "AllowAllPolicy")
                and os_resolve_model is not None
                and _ast_references_ident(os_resolve_model, "DEFAULT_ONESHOT_MODEL")
                and gw_mem_snap is not None
                and (
                    _ast_contains_non_docstring_str(gw_mem_snap, "PROACTIVE_PREFERENCES.md")
                    or (
                        _ast_has_call(gw_mem_snap, "_read_memory_snapshot_parts", attr_only=True)
                        and gw_mem_snap_parts is not None
                        and _ast_contains_non_docstring_str(gw_mem_snap_parts, "PROACTIVE_PREFERENCES.md")
                    )
                )
                and gw_proactive_ctx is not None
                and _ast_has_call(gw_proactive_ctx, "_recent_proactive_ticket_summaries", attr_only=True)
                and _ast_has_call(gw_proactive_ctx, "compute_proactive_engagement_feedback")
                and _ast_has_call(gw_proactive_ctx, "build_life_context_pack")
                and gw_run_worker is not None
                and (
                    (
                        _ast_has_call(gw_run_worker, "_deliver_outbound", attr_only=True)
                        and not _ast_has_call(gw_run_worker, "_deliver_outbound", required_kw_names={"delivery_cwd"}, attr_only=True)
                    )
                    or (
                        _ast_has_call(gw_run_worker, "_deliver_segmented_reply", attr_only=True)
                        and not _ast_has_call(gw_run_worker, "_deliver_segmented_reply", required_kw_names={"delivery_cwd"}, attr_only=True)
                        and gw_deliver_segmented is not None
                        and _ast_has_call(gw_deliver_segmented, "_deliver_outbound", attr_only=True)
                    )
                    or (
                        (
                            _ast_has_call(gw_run_worker, "_enqueue_worker_handoff", attr_only=True)
                            or _ast_has_call(gw_run_worker, "_process_worker_handoff", attr_only=True)
                        )
                        and _ast_has_call(gw_run_worker, "_materialize_worker_deliverables", attr_only=True)
                        and not _ast_has_call(gw_run_worker, "_deliver_outbound", required_kw_names={"delivery_cwd"}, attr_only=True)
                        and gw_deliver_segmented is not None
                        and _ast_has_call(gw_deliver_segmented, "_deliver_outbound", attr_only=True)
                    )
                )
                and gw_get_proactive is not None
                and _ast_references_ident(gw_get_proactive, "DEFAULT_PROACTIVE_RULES")
                and "_proactive_session_id" in agy_gateway_src
                and "_worker_sem" in agy_gateway_src
            ),
            "backends/agy/{triage,gateway,oneshot}.py: AGY must maintain Codex-parity proactive orchestration (DEFAULT_PROACTIVE_RULES, PROACTIVE_PREFERENCES.md, stateful _proactive_session_id, recent_tickets/proactive_feedback/life_context, concurrent _worker_sem, worker ticket worktree deliverable resolution & DSH_SUPERAGENT_MOMO_SOURCE_ID, and fast DEFAULT_ONESHOT_MODEL default)",
        )
        agy_mcp_bridge_for_router = read("Apps/MacApp/Runtime/backends/agy/mcp_bridge.py")
        FAILURES.extend(
            _find_agy_chat_router_isolation_violations(
                agy_gateway_src,
                agy_policies,
                agy_mcp_bridge_for_router,
            )
        )
    except SyntaxError as exc:
        FAILURES.append(f"backends/agy/policies.py or acp_client.py: syntax error during AST invariant check: {exc}")

    agy_illust = read("Apps/MacApp/Runtime/backends/agy/illustrations.py")
    try:
        illust_ast = ast.parse(agy_illust, filename="illustrations.py")
        fn_owned = _find_func_ast(illust_ast, "_is_turn_owned_brain_path")
        fn_validate = _find_func_ast(illust_ast, "_validate_brain_image_path")
        fn_open = _find_func_ast(illust_ast, "_open_verified_brain_image")
        fn_unlink_draft = _find_func_ast(illust_ast, "_unlink_verified_brain_draft")
        fn_scan = _find_func_ast(illust_ast, "_scan_new_brain_images")
        fn_scene = _find_func_ast(illust_ast, "_extract_scene_text", class_name="AgyIllustrationGenerator")
        fn_prepare = _find_func_ast(illust_ast, "prepare", class_name="AgyIllustrationGenerator")
        fn_turn = _find_func_ast(illust_ast, "_run_image_subagent_turn", class_name="AgyIllustrationGenerator")

        owned_checks_depth = fn_owned is not None and any(
            isinstance(n, ast.Compare)
            and any(isinstance(c, ast.Constant) and c.value == 2 for c in (n.left, *n.comparators))
            and _ast_has_call(n, "len")
            for n in ast.walk(fn_owned)
        )
        open_has_bare_unlink = fn_open is not None and any(
            isinstance(n, ast.Call)
            and isinstance(n.func, ast.Attribute)
            and n.func.attr == "unlink"
            and not any(kw.arg == "dir_fd" for kw in n.keywords)
            for n in ast.walk(fn_open)
        )
        illust_has_bare_unlink = any(
            isinstance(n, ast.Call)
            and isinstance(n.func, ast.Attribute)
            and n.func.attr == "unlink"
            and not any(kw.arg == "dir_fd" for kw in n.keywords)
            for n in ast.walk(illust_ast)
        )

        check(
            bool(
                fn_owned is not None
                and _ast_has_call(fn_owned, "relative_to", attr_only=True)
                and owned_checks_depth
                and _ast_references_ident(fn_owned, "slug")
                and _ast_references_ident(fn_owned, "owned_dirs")
            ),
            "backends/agy/illustrations.py: _is_turn_owned_brain_path must enforce relative_to(brain_root), depth >= 2, and slug/owned_dirs ownership check",
        )
        check(
            bool(
                fn_validate is not None
                and _ast_has_call(fn_validate, "is_relative_to", attr_only=True)
                and _ast_has_call(fn_validate, "is_symlink", attr_only=True)
                and _ast_has_call(
                    fn_validate,
                    "_is_turn_owned_brain_path",
                    required_kw_names={"slug", "owned_dirs"},
                )
            ),
            "backends/agy/illustrations.py: _validate_brain_image_path must enforce is_relative_to, is_symlink rejection, and _is_turn_owned_brain_path(slug=..., owned_dirs=...)",
        )
        check(
            bool(
                fn_open is not None
                and _ast_has_call(fn_open, "is_relative_to", attr_only=True)
                and _ast_has_call(
                    fn_open,
                    "_is_turn_owned_brain_path",
                    required_kw_names={"slug", "owned_dirs"},
                )
                and _ast_has_call(fn_open, "open", required_kw_names={"dir_fd"}, attr_only=True)
                and _ast_references_ident(fn_open, "O_NOFOLLOW")
                and _ast_references_ident(fn_open, "O_DIRECTORY")
                and _ast_has_call(
                    fn_open,
                    "stat",
                    required_keywords={"follow_symlinks": False},
                    required_kw_names={"dir_fd"},
                    attr_only=True,
                )
                and _ast_has_call(fn_open, "unlink", required_kw_names={"dir_fd"}, attr_only=True)
                and not open_has_bare_unlink
            ),
            "backends/agy/illustrations.py: _open_verified_brain_image must enforce dir_fd + O_DIRECTORY + O_NOFOLLOW walk, _is_turn_owned_brain_path, and (dev, ino)-verified dir_fd os.unlink without bare unlink()",
        )
        check(
            bool(
                fn_unlink_draft is not None
                and _ast_has_call(fn_unlink_draft, "is_relative_to", attr_only=True)
                and _ast_has_call(
                    fn_unlink_draft,
                    "_is_turn_owned_brain_path",
                    required_kw_names={"slug", "owned_dirs"},
                )
                and _ast_has_call(fn_unlink_draft, "open", required_kw_names={"dir_fd"}, attr_only=True)
                and _ast_references_ident(fn_unlink_draft, "O_NOFOLLOW")
                and _ast_references_ident(fn_unlink_draft, "O_DIRECTORY")
                and _ast_has_call(
                    fn_unlink_draft,
                    "stat",
                    required_keywords={"follow_symlinks": False},
                    required_kw_names={"dir_fd"},
                    attr_only=True,
                )
                and _ast_has_call(fn_unlink_draft, "unlink", required_kw_names={"dir_fd"}, attr_only=True)
                and not illust_has_bare_unlink
            ),
            "backends/agy/illustrations.py: draft cleanup must enforce dir_fd + O_DIRECTORY + O_NOFOLLOW + (dev, ino)-verified unlink with zero bare unlink() calls",
        )
        check(
            bool(
                fn_scan is not None
                and _ast_has_call(
                    fn_scan,
                    "_is_turn_owned_brain_path",
                    required_kw_names={"slug", "owned_dirs"},
                )
            ),
            "backends/agy/illustrations.py: _scan_new_brain_images must strictly gate fallback candidates via _is_turn_owned_brain_path",
        )
        check(
            bool(
                fn_scene is not None
                and _ast_has_call(fn_scene, "McpOnlyPolicy")
                and _ast_has_call(fn_scene, "EphemeralMcpHttpServer")
                and _ast_has_call(fn_scene, "background_provider_request")
                and fn_prepare is not None
                and _ast_has_call(fn_prepare, "_acquire_image_lock", attr_only=True)
                and fn_turn is not None
                and _ast_has_call(fn_turn, "ImageGeneratorOnlyPolicy")
                and _ast_has_call(fn_turn, "background_provider_request")
                and _ast_has_call(fn_turn, "_acquire_image_lock", attr_only=True)
                and _ast_has_call(fn_turn, "_extract_owned_brain_dirs")
                and _ast_has_call(fn_turn, "_validate_brain_image_path")
                and _ast_has_call(fn_turn, "_read_decode_and_cleanup_brain_image")
                and not _ast_contains_non_docstring_str(illust_ast, "allow_always")
            ),
            "backends/agy/illustrations.py: AgyIllustrationGenerator must enforce ImageGeneratorOnlyPolicy, EphemeralMcpHttpServer + McpOnlyPolicy, single-concurrency lock across prepare/generate, background_provider_request cooldowns, and turn ownership without allow_always",
        )
    except SyntaxError as exc:
        FAILURES.append(f"backends/agy/illustrations.py: syntax error during AST invariant check: {exc}")

    agy_dream = read("Apps/MacApp/Runtime/backends/agy/dream.py")
    agy_mcp_bridge = read("Apps/MacApp/Runtime/backends/agy/mcp_bridge.py")
    agy_oneshot = read("Apps/MacApp/Runtime/backends/agy/oneshot.py")
    try:
        dream_ast = ast.parse(agy_dream, filename="dream.py")
        fn_dream_prompt = _find_func_ast(dream_ast, "_build_dream_system_prompt")
        fn_dream_act = _find_func_ast(dream_ast, "_validate_core_memory_action")
        valid_core_actions: set[str] | None = None
        for node in dream_ast.body:
            if (
                isinstance(node, ast.Assign)
                and any(isinstance(t, ast.Name) and t.id == "_VALID_CORE_MEMORY_ACTIONS" for t in node.targets)
            ):
                if isinstance(node.value, ast.Call) and len(node.value.args) == 1:
                    val = ast.literal_eval(node.value.args[0])
                    if isinstance(val, (set, list, tuple)):
                        valid_core_actions = set(val)

        mcp_schema_violations = _find_core_memory_mcp_schema_violations(agy_mcp_bridge)

        oneshot_ast = ast.parse(agy_oneshot, filename="oneshot.py")
        fn_curator = _find_func_ast(oneshot_ast, "run_agy_curator_loop")
        fn_close_shared = _find_func_ast(oneshot_ast, "close_shared_oneshot_pool")
        check(
            bool(
                valid_core_actions == {"add", "patch", "remove"}
                and fn_dream_act is not None
                and not _ast_has_str_compare(fn_dream_act, "replace")
                and fn_dream_prompt is not None
                and _ast_contains_non_docstring_str(fn_dream_prompt, "add|patch|remove")
                and not _ast_contains_non_docstring_str(fn_dream_prompt, "add|replace|remove")
                and not mcp_schema_violations
            ),
            "backends/agy/dream.py + mcp_bridge.py: core memory action schema (top-level and operations.items) must use canonical add/patch/remove (never unknown 'replace')"
            + (f" ({'; '.join(mcp_schema_violations)})" if mcp_schema_violations else ""),
        )
        check(
            bool(
                fn_curator is not None
                and _ast_has_call(fn_curator, "shared_curator_pool")
                and not _ast_has_call(fn_curator, "shared_oneshot_pool")
                and fn_close_shared is not None
                and _ast_references_ident(fn_close_shared, "_SHARED_CURATOR_POOLS")
            ),
            "backends/agy/oneshot.py: run_agy_curator_loop must use isolated shared_curator_pool (never starving shared_oneshot_pool) and close_shared_oneshot_pool must tear down curator pools",
        )
    except (SyntaxError, ValueError) as exc:
        FAILURES.append(f"backends/agy/dream.py, mcp_bridge.py, or oneshot.py: AST invariant check error: {exc}")
    momo_cli_src = read("Apps/MacApp/Runtime/momo_cli.py")
    try:
        momo_cli_ast = ast.parse(momo_cli_src, filename="momo_cli.py")
        parser_calls = 0
        subparser_calls = 0
        missing_abbrev: list[str] = []
        for node in ast.walk(momo_cli_ast):
            if not isinstance(node, ast.Call):
                continue
            fn_name = (
                node.func.attr
                if isinstance(node.func, ast.Attribute)
                else (node.func.id if isinstance(node.func, ast.Name) else "")
            )
            if fn_name not in ("ArgumentParser", "add_parser"):
                continue
            if fn_name == "ArgumentParser":
                parser_calls += 1
            else:
                subparser_calls += 1
            has_false = any(
                kw.arg == "allow_abbrev" and isinstance(kw.value, ast.Constant) and kw.value.value is False
                for kw in node.keywords
            )
            if not has_false:
                missing_abbrev.append(f"{fn_name}@L{node.lineno}")
        check(
            parser_calls >= 1 and subparser_calls >= 20 and not missing_abbrev,
            f"momo_cli.py: ArgumentParser and every sub.add_parser() must explicitly set allow_abbrev=False (missing: {missing_abbrev})",
        )
    except SyntaxError as exc:
        FAILURES.append(f"momo_cli.py: syntax error during AST invariant check: {exc}")

    # 35. Inline source-link non-blocking submission, non-transient retry stop & anchored failed-message ordering
    prepare_submission_body = phone_context_sync.split("func prepareSubmission(", 1)[1].split("func tombstoneMacSession(", 1)[0]
    android_conv_store = read("Apps/AndroidApp/app/src/main/java/com/momoagent/android/remote/ConversationStore.kt")
    check(
        "throw SyncError.sourceChanged" not in prepare_submission_body
        and "if source.receipt == nil" in prepare_submission_body
        and "(!task.needsReview && connectionState != .unavailable)" not in remote_store
        and "(!task.deliveryFailed || task.backgroundMessageIDs != nil)" in remote_store,
        "PhoneContextSync & RemoteTaskStore: inline momoagent://source/ links in text must never throw SyncError.sourceChanged or redundantly re-POST synced sources, and deliverPending must never auto-retry permanently failed tasks",
    )
    check(
        "var afterMessageSeq: Int? = nil" in remote_store
        and "insertedFailedBuckets" in chat_snapshot
        and "func failedInsertionIndex(" in chat_snapshot
        and "val afterMessageSeq: Int? = null" in android_conv_store
        and "insertedFailedBuckets" in android_conv_store,
        "RemoteTaskStore + ChatRenderSnapshot + Android ConversationStore: failed outbox messages must anchor via afterMessageSeq (with chronological fallback) instead of appending below newer confirmed messages",
    )

    # 36. First-principles iOS concurrency hygiene: zero blocking FFI on Swift cooperative pool,
    #     nonisolated Tailnet streaming, off-MainActor HealthKit collection queries, feedback-loop-free
    #     PhoneSources sync, and zero per-keystroke Task allocation in RemoteTaskStore.setDraft
    tailscale_node_swift = read("Vendor/TailscaleKit/swift/TailscaleKit/TailscaleNode.swift")
    check(
        "Task.detached" not in tailscale_node_swift
        and "TsnetMoMoStreamOpenAsync(" in tailscale_node_swift
        and "TsnetMoMoStreamReadAsync(" in tailscale_node_swift
        and "blockingFFIQueue" in tailscale_node_swift
        and "//export TsnetMoMoStreamOpenAsync" in direct_go
        and "//export TsnetMoMoStreamReadAsync" in direct_go
        and "private nonisolated static func makeDirectChunkStream(" in embedded_tailnet
        and "TailscaleNode.create(" in embedded_tailnet,
        "TailscaleKit & EmbeddedTailnet: must never run blocking CGo FFI inside Task.detached on Swift's cooperative pool; hot-path streams must use goroutine-backed async callbacks and nonisolated chunk unfolding",
    )
    sources_read_body = phone_sources_reader.split("func read(", 1)[1].split("private nonisolated static func queryCalendarRecords", 1)[0]
    check(
        "updateMonitoring()" not in sources_read_body
        and "guard didAppend else { return }" in phone_sources_reader
        and "lastLocationRequestAt" in phone_sources_reader
        and "lastSyncedDigest" in sources_sync_swift
        and "handleSourceChange(" in sources_sync_swift,
        "PhoneSourcesReader & PhoneSourcesSync: read(.visits) must not call updateMonitoring(), didUpdateLocations must only notify on actual appends, and PhoneSourcesSync must coalesce per-kind changes with content-digest idempotency",
    )
    check(
        "private nonisolated static func readSnapshotOffMain(" in health_reader_swift
        and "HKStatisticsCollectionQuery(" in health_reader_swift
        and "lastSyncedDigest" in health_sync_swift
        and "draftSaveWorkItem: DispatchWorkItem?" in remote_store
        and "draftSaveTask" not in remote_store,
        "PhoneHealthReader/Sync & RemoteTaskStore: HealthKit reads must run off MainActor via HKStatisticsCollectionQuery with digest idempotency, and RemoteTaskStore.setDraft must debounce via DispatchWorkItem without per-keystroke Task allocation",
    )

    # 37. Android transport security, multi-locale strings.xml parity, and WebView recovery/sanitizer parity
    android_net_sec = read("Apps/AndroidApp/app/src/main/res/xml/network_security_config.xml")
    android_agent_api = read("Apps/AndroidApp/app/src/main/java/com/momoagent/android/data/AgentApi.kt")
    android_markdown_js = read("Apps/AndroidApp/app/src/main/assets/chat/markdown-document.js")
    for violation in _find_android_cleartext_guard_violations(android_net_sec, android_agent_api):
        FAILURES.append(f"Android cleartext security: {violation}")
    for violation in _find_android_strings_violations(ROOT / "Apps/AndroidApp/app/src/main/res"):
        FAILURES.append(f"Android strings.xml parity: {violation}")
    for violation in _find_android_webview_violations(
        ROOT / "Apps/AndroidApp/app/src/main/java",
        android_markdown_js,
    ):
        FAILURES.append(f"Android WebView contract: {violation}")

    # 38. Today todo rollover parity: unbounded rollover across interest_reading.py &
    #     situational_context.py (all incomplete todos roll over without collapsing),
    #     morning rollover before list_today_editions, and refresh preservation
    sit_ctx_py = read("Apps/MacApp/Context/situational_context.py")
    ir_models_swift = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/InterestReadingModels.swift")
    m_load_today_ed = re.search(r"def load_today_edition\([\s\S]{0,6000}?\n    # ── Daily Work & Life Todos", ir_py)
    m_rollover_fn = re.search(r"def rollover_pending_todos\([\s\S]{0,10000}?\n    def load_prior_auto_candidates\(", ir_py)
    m_save_auto = re.search(r"def save_auto_todos\([\s\S]{0,8000}?\n    def add_manual_todo\(", ir_py)
    m_sit_todos = re.search(r"def _load_open_today_todos\([\s\S]{0,12000}?\ndef read_situational_context\(", sit_ctx_py)
    check(
        bool(m_rollover_fn)
        and "WHERE completed = 0" in m_rollover_fn.group(0)
        and "AND (origin = 'manual' OR status = 'confirmed')" not in m_rollover_fn.group(0)
        and bool(m_sit_todos)
        and "AND day <= ?" in m_sit_todos.group(0)
        and '"is_aging_backlog": False' in m_sit_todos.group(0)
        and bool(m_load_today_ed)
        and m_load_today_ed.group(0).find("self.rollover_pending_todos(") != -1
        and m_load_today_ed.group(0).find("self.list_today_editions(") != -1
        and m_load_today_ed.group(0).find("self.rollover_pending_todos(")
        < m_load_today_ed.group(0).find("self.list_today_editions(")
        and bool(m_save_auto)
        and "carried_from_day=''" in m_save_auto.group(0).replace(" ", "")
        and "AgingBacklogView" not in today_ui
        and "carriedDays > Self.agingCollapseThresholdDays" not in ir_models_swift,
        "interest_reading.py / situational_context.py / TodayMagazineView.swift: all incomplete todos must roll over without day caps or aging collapse, morning rollover must run before list_today_editions, and save_auto_todos must preserve carried-over auto todos",
    )

    # 39. Watch cold-wake WatchConnectivity 2.00s CPU watchdog budget invariants
    watch_composition_swift = read("Apps/WatchApp/Bootstrap/WatchComposition.swift")
    watch_delegate_swift = read("Apps/WatchApp/Platform/WatchApplicationDelegate.swift")
    recording_status_swift = read("Packages/MoMoAgentKit/Sources/MoMoRecording/Ledger/RecordingStatus.swift")
    m_set_presentation = re.search(r"func setPresentationActive\([\s\S]{0,600}?\n    \}", watch_runtime_swift)
    m_begin_grant = re.search(r"func beginConnectivityGrant\([\s\S]{0,600}?\n    \}", watch_runtime_swift)
    check(
        "Task.detached" not in watch_composition_swift
        and "Self.repairProtectionTreeIfNeeded(at: support)" in watch_composition_swift
        and '".protection-repaired-v1"' in watch_composition_swift
        and "guard !Task.isCancelled, skippedErrors == 0 else { return .incomplete }" in watch_composition_swift
        and "runtime?.cancelForegroundMaintenance()" in watch_delegate_swift,
        "WatchComposition.swift & WatchApplicationDelegate.swift: file-protection tree repair must be marker-gated, error-checked, foreground-only (no Task.detached in WatchComposition), and cancelled on background/grant",
    )
    m_cold_status = re.search(r"public func coldStatus\([\s\S]{0,900}?\n    \}", recording_status_swift)
    check(
        bool(m_cold_status
             and "pendingByteSummary()" in m_cold_status.group(0)
             and "queueSummary(" not in m_cold_status.group(0))
        and "public func pendingByteSummary()" in recording_status_swift
        and "idx_chunks_session_epoch_frame ON chunks(session_id, epoch_id, frame_end)" in recording_store_swift
        and "idx_chunks_state_bytes ON chunks(state, byte_count)" in recording_store_swift
        and "SELECT COALESCE(MAX(frame_end), 0) FROM chunks WHERE session_id=? AND epoch_id=?" in recording_store_swift
        and "epoch_id IS NULL OR frame_end IS NULL" not in recording_store_swift
        and "UNION ALL" in recording_store_swift
        and "guard metadata.byteCount > 0" in recording_store_swift,
        "RecordingStatus.swift & RecordingStore.swift: coldStatus and sealedEndFrame must use covering indexed columns (epoch_id, frame_end, byte_count) with UNION ALL (no unindexed OR) and byteCount > 0 validation",
    )
    check(
        "cleanupAcknowledgedChunks(limit: 1, pruneHistory: false)" in watch_runtime_swift
        and "applyReconciliationResponse(response, pruneHistory: !connectivityGrant)" in watch_runtime_swift
        and "submitFileBatch(maximumScanned: connectivityGrant ? 32 : 512)" in watch_runtime_swift
        and "store.pendingByteSummary()" in watch_runtime_swift
        and "!fileProtectionRepaired" in watch_runtime_swift
        and bool(m_set_presentation and "cancelForegroundMaintenance()" in m_set_presentation.group(0))
        and bool(m_begin_grant and "cancelForegroundMaintenance()" in m_begin_grant.group(0)),
        "WatchRuntime.swift: connectivityGrant must skip historical ledger pruning, bound file scans to 32, refresh pendingChunkCount+pendingBytes together, memoize completed maintenance, and cancel foreground maintenance in both setPresentationActive and beginConnectivityGrant",
    )

    # 40. Repo-wide per-request SQLite DDL & per-connection PRAGMA caching (§2), Python `__all__` symmetry,
    #     SuperAgent upstream patch manifest sanity, and runtime momo-choices parser-differential guard (§6)
    for violation in _find_uncached_per_request_sqlite_ddl_violations(ROOT / "Apps/MacApp"):
        FAILURES.append(f"SQLite DDL cache hygiene: {violation}")
    for violation in _find_sqlite_cached_per_connection_pragma_violations(ROOT / "Apps/MacApp"):
        FAILURES.append(f"SQLite per-connection PRAGMA hygiene: {violation}")
    for violation in _find_python_module_all_export_violations(ROOT / "Apps/MacApp"):
        FAILURES.append(f"Python __all__ export integrity: {violation}")
    for violation in _find_superagent_upstream_manifest_violations(read("Vendor/SuperAgent.UPSTREAM.json")):
        FAILURES.append(f"SuperAgent UPSTREAM manifest: {violation}")
    for violation in _find_runtime_momo_choices_flat_regex_violations(ROOT / "Apps/MacApp/Runtime"):
        FAILURES.append(f"Runtime momo-choices parser hygiene: {violation}")

    # 41. DERP upload headroom, attachment lane isolation, honest receive-body 408 classification,
    #     and direct MoMo chat ignore/unlinked-attach reply invariants
    m_read_idle = re.search(r"ReadIdleTimeout:\s*(\d+)\s*\*\s*time\.Second", momo_bridge)
    m_ping_timeout = re.search(r"PingTimeout:\s*(\d+)\s*\*\s*time\.Second", momo_bridge)
    check(
        bool(m_read_idle and int(m_read_idle.group(1)) >= 25)
        and bool(m_ping_timeout and int(m_ping_timeout.group(1)) >= 15)
        and '"attachments"' in momo_bridge
        and re.search(r"\bcase\b[^\n]*\battachments\b", transport) is not None
        and "self = .attachments" in transport,
        "momo_client_bridge.go & EmbeddedTailnetTransport.swift: DERP HTTP/2 keepalive must allow ReadIdleTimeout >= 25s and PingTimeout >= 15s, and large chat attachment POSTs (> 32 KB) must isolate on the .attachments lane",
    )
    check(
        re.search(r"""stage\s*==\s*['"]receive-body['"]""", access_py) is not None
        and "status=408" in access_py
        and re.search(r"""\(['"]POST['"],\s*['"]PATCH['"],\s*['"]PUT['"],\s*['"]DELETE['"]\)""", access_py) is not None
        and "request[UPLOAD_STAGE] = 'receive-body'" in access_py,
        "access_server.py: client disconnects during receive-body on body-bearing requests (including JSON/SSE chat messages) must log receive-body and return HTTP 408 instead of masking as 503 Mac Agent unavailable",
    )
    superagent_main_tools = read("Vendor/SuperAgent/src/app/tools/main.ts")
    superagent_replies = read("Vendor/SuperAgent/src/core/replies.ts")
    superagent_gateway_py = read("Apps/MacApp/Runtime/superagent_gateway.py")
    check(
        "covered_by_trigger_id" in superagent_main_tools
        and "code: 'coveredBy'" in superagent_main_tools
        and "def _covered_by_trigger_id(" in superagent_gateway_py
        and "def _sibling_trigger_has_response(" in superagent_gateway_py
        and "trigger.human && this.isMomoChat(trigger.channel)" in superagent_replies,
        "SuperAgent & superagent_gateway.py: direct MoMo chat ignore must require a queued reply or verified covered_by_trigger_id (coveredBy), and unlinked attached MoMo chat follow-ups must record acceptedSteer after worker read + acknowledgement",
    )

    # 42. Mac release mirror fallback (ModelScope primary + GitHub fallback with full verification)
    desktop_updater_core = read("Apps/MacApp/Desktop/DesktopUpdaterCore.swift")
    desktop_updater = read("Apps/MacApp/Desktop/DesktopUpdater.swift")
    release_workflow = read(".github/workflows/release.yml")
    mirror_upload_script = read("Scripts/upload-release-mirror.py")
    check(
        "enum DesktopReleaseMirror" in desktop_updater_core
        and "var orderedDownloadURLs: [URL]" in desktop_updater_core
        and "static func parseMirrorManifest(" in desktop_updater_core
        and "isAllowedMirrorURL(" in desktop_updater_core
        and "release.orderedDownloadURLs" in desktop_updater
        and "fetchLatestReleaseFromMirror()" in desktop_updater
        and "Scripts/upload-release-mirror.py" in release_workflow
        and "verify_anonymous_download(" in mirror_upload_script,
        "DesktopUpdater & release.yml: Mac auto-updater must support ModelScope mirror-first download + latest.json fallback with host/SHA-256 verification and automatic GitHub fallback, wired to Scripts/upload-release-mirror.py",
    )

    # 43. Playback speech-leveling DSP invariants (Issue #335):
    #     - MoMoAudioDSP must remain pure-Swift/Accelerate/AVFoundation and linked ONLY by Mac & iOS apps (never Watch targets)
    #     - Mac & iPhone original audio playback and voiceprint sample previews must route through MoMoAudioDSP
    #     - Playback DSP must never mutate original on-disk audio archives or Watch capture mode
    kit_pkg_swift = read("Packages/MoMoAgentKit/Package.swift")
    project_yml = read("project.yml")
    pbxproj = read("MoMoAgent.xcodeproj/project.pbxproj")
    check(
        '.library(name: "MoMoAudioDSP", targets: ["MoMoAudioDSP"])' in kit_pkg_swift
        and bool(re.search(r'\.target\s*\(\s*name:\s*"MoMoAudioDSP"\s*\)', kit_pkg_swift)),
        "Packages/MoMoAgentKit/Package.swift: MoMoAudioDSP must be exported as a zero-third-party-dependency library product",
    )

    for app_target in ("MoMoAgentMac", "MoMoAgent"):
        yml_sec = _yaml_target_section(project_yml, app_target)
        pbx_blk = _pbx_target_block(pbxproj, app_target)
        check(
            "product: MoMoAudioDSP" in yml_sec and "/* MoMoAudioDSP */" in pbx_blk,
            f"project.yml & project.pbxproj: {app_target} must link MoMoAudioDSP",
        )
    for watch_target in ("MoMoAgentWatch", "MoMoAgentWatchWidget"):
        yml_sec = _yaml_target_section(project_yml, watch_target)
        pbx_blk = _pbx_target_block(pbxproj, watch_target)
        check(
            bool(yml_sec) and bool(pbx_blk)
            and "MoMoAudioDSP" not in yml_sec
            and "MoMoAudioDSP" not in pbx_blk,
            f"project.yml & project.pbxproj: {watch_target} must NEVER link MoMoAudioDSP",
        )
    watch_dsp_imports = [
        str(p.relative_to(ROOT))
        for watch_dir in ("Apps/WatchApp", "Apps/WatchWidget", "Apps/WatchShared")
        for p in sorted((ROOT / watch_dir).rglob("*.swift"))
        if re.search(r"^\s*import\s+MoMoAudioDSP\b", p.read_text(encoding="utf-8"), re.M)
    ]
    check(
        not watch_dsp_imports,
        f"Watch sources must NEVER import MoMoAudioDSP (found in: {watch_dsp_imports})",
    )

    desktop_audio_player_swift = read("Apps/MacApp/Desktop/DesktopAudioPlayer.swift")
    desktop_voiceprints_swift = read("Apps/MacApp/Desktop/DesktopVoiceprints.swift")
    playback_session_swift = read("Apps/iPhoneApp/Platform/AudioPlayback/PlaybackAudioSession.swift")
    playback_pcm_reader_swift = read("Apps/iPhoneApp/Platform/AudioPlayback/PlaybackPCMReader.swift")
    speaker_profiles_swift = read("Apps/iPhoneApp/Features/Settings/SpeakerProfilesView.swift")
    settings_view_swift = read("Apps/iPhoneApp/Features/Settings/SettingsView.swift")
    dsp_renderer_swift = read("Packages/MoMoAgentKit/Sources/MoMoAudioDSP/EnhancedPlaybackAudioRenderer.swift")
    watch_audio_session_swift = read("Apps/WatchApp/Platform/WatchAudioSession.swift")
    check(
        "import MoMoAudioDSP" in desktop_audio_player_swift
        and _has_swift_call_site(desktop_audio_player_swift, "renderEnhancedWAV")
        and _has_swift_call_site(desktop_audio_player_swift, "renderEnhancedCAF")
        and "SpeechPlaybackPipeline.isEnhancementEnabled" in desktop_audio_player_swift
        and bool(re.search(r"\bwithTaskCancellationHandler\s*[\(\{]", _strip_swift_comments_and_strings(desktop_audio_player_swift)))
        and "import MoMoAudioDSP" in desktop_voiceprints_swift
        and _has_swift_call_site(desktop_voiceprints_swift, "makeEnhancedAudioPlayer")
        and "playGeneration" in desktop_voiceprints_swift
        and bool(re.search(r"\bwithTaskCancellationHandler\s*[\(\{]", _strip_swift_comments_and_strings(dsp_renderer_swift))),
        "DesktopAudioPlayer.swift & DesktopVoiceprints.swift: Mac transcript and voiceprint playback must route through MoMoAudioDSP with detached cancellation forwarding and generation fencing",
    )
    check(
        "import MoMoAudioDSP" in playback_session_swift
        and "SpeechPlaybackPipeline.isEnhancementEnabled" in playback_session_swift
        and "enhancedWAVCache" in playback_session_swift
        and _has_swift_call_site(playback_session_swift, "enhancedWAVData")
        and _has_swift_call_site(playback_session_swift, "writeEnhancedClip")
        and "import MoMoAudioDSP" in playback_pcm_reader_swift
        and _has_swift_call_site(playback_pcm_reader_swift, "renderEnhancedWAV")
        and _has_swift_call_site(playback_pcm_reader_swift, "renderEnhancedCAF")
        and "import MoMoAudioDSP" in speaker_profiles_swift
        and _has_swift_call_site(speaker_profiles_swift, "makeEnhancedAudioPlayer")
        and "VoiceprintSamplePlaybackCoordinator" in speaker_profiles_swift
        and "PlaybackEarphoneLeaseBridge" in _strip_swift_comments_and_strings(phone_runtime)
        and _has_swift_call_site(phone_runtime, "acquireAudioSessionLease")
        and _has_swift_call_site(phone_runtime, "releaseAudioSessionLease")
        and _has_swift_call_site(settings_view_swift, "acquireAudioSessionLease")
        and _has_swift_call_site(settings_view_swift, "releaseAudioSessionLease"),
        "PlaybackAudioSession / PlaybackPCMReader / SpeakerProfilesView / PhoneRuntime / SettingsView: iPhone playback and voiceprint previews must route through MoMoAudioDSP with WAV caching and wired UUID-leased audio-session call sites",
    )
    for dsp_violation in _find_playback_dsp_safety_violations(
        dsp_renderer_swift, playback_pcm_reader_swift, desktop_audio_player_swift
    ):
        FAILURES.append(dsp_violation)
    check(
        "mode: .default" in watch_audio_session_swift
        and "mode: .voiceChat" not in watch_audio_session_swift
        and "mode: .videoChat" not in watch_audio_session_swift,
        "WatchAudioSession: playback DSP must never alter Watch .default capture mode",
    )

    # 39. macOS 26 SwiftUI SelectionOverlay + Lazy*Stack/Lazy*Grid livelock & @autoreleasepool memory-leak guard:
    #     Every `.textSelection(.enabled)` reachable on macOS inside any SwiftUI Lazy container across
    #     Apps/ClientUI/ and Apps/MacApp/ MUST be guarded with `#if !os(macOS)` / `#if os(iOS)`.
    lazy_text_sel_violations: list[str] = []
    for swift_root in (ROOT / "Apps" / "ClientUI", ROOT / "Apps" / "MacApp"):
        for swift_file in sorted(swift_root.rglob("*.swift")):
            rel_path = swift_file.relative_to(ROOT).as_posix()
            lazy_text_sel_violations.extend(
                _find_unguarded_macos_lazy_text_selection_violations(
                    swift_file.read_text(encoding="utf-8"),
                    rel_path,
                )
            )
    for violation in lazy_text_sel_violations:
        FAILURES.append(violation)

    # 44. Swift 6.2 / Xcode 26.6 memberwise-init compatibility sweep across Apps/ and Packages/:
    #     Plain `private var/let` stored properties without an explicit `init(...)` synthesize a `private`
    #     memberwise init on Xcode 26.6 (Swift 6.2) even when local Xcode 27.0+ accepts default values.
    swift_init_violations: list[str] = []
    for swift_root in (ROOT / "Apps", ROOT / "Packages"):
        for swift_file in sorted(swift_root.rglob("*.swift")):
            if ".build" in swift_file.parts:
                continue
            rel_path = swift_file.relative_to(ROOT).as_posix()
            swift_init_violations.extend(
                _find_swift_private_stored_memberwise_init_violations(
                    swift_file.read_text(encoding="utf-8"),
                    rel_path,
                )
            )
    for violation in swift_init_violations:
        FAILURES.append(violation)

    # 45. GitHub Actions workflow hygiene sweep (catches release/cron workflow bugs before merge):
    #     - Any `xcodebuild` command piped through `tail`/`grep`/`tee` must enable `pipefail`.
    #     - Every `repository_dispatch` `client_payload` must stay within GitHub's 10-property ceiling.
    #     - Workflow YAML (when PyYAML is installed) and bash `run:` blocks must pass syntax checks.
    workflow_violations: list[str] = []
    workflows_dir = ROOT / ".github" / "workflows"
    if workflows_dir.is_dir():
        wf_files = sorted(
            p for p in workflows_dir.iterdir() if p.is_file() and p.suffix in {".yml", ".yaml"}
        )
        for wf_file in wf_files:
            rel_path = wf_file.relative_to(ROOT).as_posix()
            wf_text = wf_file.read_text(encoding="utf-8")
            workflow_violations.extend(_find_unprotected_workflow_xcodebuild_pipes(wf_text, rel_path))
            workflow_violations.extend(_find_workflow_dispatch_payload_violations(wf_text, rel_path))
            workflow_violations.extend(_find_workflow_yaml_and_shell_violations(wf_text, rel_path))
    for violation in workflow_violations:
        FAILURES.append(violation)

    # 40. TailscaleKit iOS WaitPool/watchdog SIGABRT fix, bounded cgo OS thread concurrency,
    #     Go crash-output persistence, and iOS background suspension hygiene:
    tailscale_go_mod = read("Vendor/TailscaleKit/go.mod")
    ts_ver_match = re.search(r"^\s*tailscale\.com\s+v(\d+)\.(\d+)\.(\d+)", tailscale_go_mod, re.MULTILINE)
    ts_ver = tuple(int(x) for x in ts_ver_match.groups()) if ts_ver_match else (0, 0, 0)
    crash_log_go = read("Vendor/TailscaleKit/momo_crash_log.go")
    suspend_body = embedded_tailnet.split("func suspendSessions() {", 1)[1].split("func prepareForSystemWake(", 1)[0]
    check(
        ts_ver >= (1, 106, 6)
        and "type momoCallbackQueue struct" in direct_go
        and "momoAsyncCallbacks.enqueue(" in direct_go
        and "clampAsyncReadBytes(" in direct_go
        and "validDirectBodyLen(" in direct_go
        and "appleCFProxySem" in proxy_go
        and "directProbeDNSSem" in proxy_go
        and "//export TsnetMoMoSetCrashLogPath" in crash_log_go
        and "debug.SetCrashOutput(" in crash_log_go
        and "configureCrashLog(path:" in tailscale_node_swift
        and "harvestPreviousGoCrashLog(" in embedded_tailnet
        and "static func summarizeGoCrashLog(" in diag
        and "isSuspended = true" in suspend_body
        and "statusRefreshTask?.cancel()" in suspend_body
        and "activeWake?.cancel()" in suspend_body
        and "pendingPathResetOnResume = true" in embedded_tailnet,
        f"TailscaleKit / EmbeddedTailnet: must keep tailscale.com >= v1.106.6 (got v{'.'.join(map(str, ts_ver))}), bounded cgo callback/proxy/DNS concurrency, debug.SetCrashOutput capture, and suspended NWPathMonitor gating",
    )

    # 46. Python RelayTunnel <-> Swift NativeRelayHost <-> Client RelayTransport wire-protocol parity (headers & body/chunk/upload limits)
    relay_access_py = read("Apps/MacApp/Access/relay_access.py")
    native_relay_swift = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/NativeRelayHost.swift")
    client_relay_swift = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/RelayTransport.swift")
    android_relay_path = ROOT / "Apps/AndroidApp/app/src/main/java/com/momoagent/android/data/RelayTransport.kt"
    android_client_relay = android_relay_path.read_text(encoding="utf-8") if android_relay_path.is_file() else None
    for violation in _find_relay_host_parity_violations(
        relay_access_py,
        native_relay_swift,
        swift_client_relay=client_relay_swift,
        android_client_relay=android_client_relay,
    ):
        FAILURES.append(f"Relay host/client parity: {violation}")

    # 47. Life Pulse proactive engagement producer <-> aggregator exhaustiveness guard
    life_pulse_py = read("Apps/MacApp/Context/life_pulse.py")
    for violation in _find_life_pulse_engagement_exhaustiveness_violations(life_pulse_py):
        FAILURES.append(f"Life Pulse engagement exhaustiveness: {violation}")

    # 48. Repo-wide Swift & Kotlin lossy float timestamp-cursor formatting sweep (<=6 decimals breaks delta sync)
    cursor_format_violations: list[str] = []
    for client_root, ext in (
        (ROOT / "Apps", "*.swift"),
        (ROOT / "Packages", "*.swift"),
        (ROOT / "Apps" / "AndroidApp" / "app" / "src" / "main", "*.kt"),
    ):
        if not client_root.is_dir():
            continue
        for src_file in sorted(client_root.rglob(ext)):
            if ".build" in src_file.parts:
                continue
            rel_path = src_file.relative_to(ROOT).as_posix()
            cursor_format_violations.extend(
                _find_lossy_float_timestamp_cursor_violations(
                    src_file.read_text(encoding="utf-8"),
                    rel_path,
                )
            )
    for violation in cursor_format_violations:
        FAILURES.append(f"Timestamp cursor precision: {violation}")

    # 49. iPhone notification-tap fast catch-up: non-blocking Pass-1 resume with optimistic wake hedge,
    #     stale-Relay wake hygiene, superseding hung pre-wake snapshots on verified recovery without
    #     aborting post-recovery snapshots or killing fresh SSE #1, bounded self-healing notification retry,
    #     and non-final notification snapshot catch-up:
    check(
        "prepareForNotificationOpen()" in phone_notifications
        and "requestNotificationSnapshotCatchUp" in phone_notifications
        and "supersedeInFlight: true" in phone_remote
        and "markCurrentSubscriptionStale()" in phone_remote
        and "noteTransportRecovery()" in phone_remote
        and "onProbeConfirmed:" in phone_remote
        and "onProbeConfirmed" in conn_mgr
        and "func resumeForForeground(" in embedded_tailnet
        and "func openWithHedge(" in embedded_tailnet
        and "transportResetEpoch" in embedded_tailnet
        and "confirmingSnapshot" in remote_store
        and "activeInboxSync" in remote_store
        and "onNotificationCatchUpLinkFailure" in remote_store
        and "supersedeInFlight: Bool = false" in remote_store
        and "func noteTransportRecovery()" in remote_store
        and "func markCurrentSubscriptionStale()" in remote_store
        and "func requestNotificationSnapshotCatchUp(" in remote_store
        and "schedulePendingNotificationRetry(" in remote_store
        and "await relayTransport?.resetConnection()" in phone_remote,
        "Notification-tap chat delivery: must arm non-blocking Pass-1 resume with unified wake/idle hedge and Relay markNeedsReset hygiene, unify inbox/notification sync via activeInboxSync, protect fresh post-recovery SSE/snapshots while superseding pre-recovery hangs, auto-retry transient failures, and use snapshots for non-final pushes",
    )

    # 50. General multi-provider quota/plan-limit classification & honest app-owned chat failure receipts
    pn_py = read("Apps/MacApp/Runtime/provider_notice.py")
    sa_dsh_ts = read("Vendor/SuperAgent/src/executor/dsh.ts")
    check(
        "def looks_like_provider_issue_line(" in pn_py
        and "用量|额度|配额|套餐|积分|消费|账单" in pn_py
        and "looks_like_provider_issue_line(" in gateway_py
        and "def _format_unaccepted_chat_failure_reply(" in gateway_py
        and "def _format_ticket_failure_reply(" in gateway_py
        and "def _active_provider_notice_for_failure(" in gateway_py
        and "failure_reply = self._format_unaccepted_chat_failure_reply(" in gateway_py
        and "failure_reply = self._format_ticket_failure_reply(" in gateway_py
        and "用量|额度|配额|套餐|积分|消费|账单" in sa_dsh_ts
        and "用量|额度|配额|套餐|积分|消费|账单" in sa_bundle,
        "provider_notice.py / superagent_gateway.py / Vendor/SuperAgent: must classify multi-provider plan/quota limits generically across Python + DSH and route app-owned failure receipts instead of masking provider/timeout errors as unaccepted requests",
    )

    # 51. MacSpeech non-blocking status/health & lock-free accelerator metadata
    #     (prevents UI freezes on Settings → Voiceprints & Transcription and /internal/v1/health timeouts
    #     both during 76s CoreML warm-up and during active MOSS/ReDimNet inference).
    bundle_mgr_swift = read("Packages/MoMoMacSpeech/Sources/MoMoMacSpeech/CoreMLBundleManager.swift")
    moss_tx_swift = read("Packages/MoMoMacSpeech/Sources/MoMoMacSpeech/MOSSTranscriber.swift")
    redimnet_swift = read("Packages/MoMoMacSpeech/Sources/MoMoMacSpeech/ReDimNetVoiceEncoder.swift")
    speech_host_swift = read("Apps/MacApp/Desktop/MacSpeechHost.swift")
    check(
        "private let stateLock = NSLock()" in bundle_mgr_swift
        and "private let mossLoadLock = NSLock()" in bundle_mgr_swift
        and "private let vadLoadLock = NSLock()" in bundle_mgr_swift
        and "public let acceleratorMask: Int32" in moss_tx_swift
        and "public let shortKvLen: Int32" in moss_tx_swift
        and "public let acceleratorMask: Int32" in redimnet_swift
        and "func refreshStatusAsync() async -> SpeechBundleStatus?" in speech_host_swift
        and "Task.detached(priority: .userInitiated)" in speech_host_swift,
        "MoMoMacSpeech / MacSpeechHost: CoreMLBundleManager must split stateLock from per-model load locks, MOSSTranscriber/ReDimNetVoiceEncoder acceleratorMask must be immutable lock-free `let` properties, and MacSpeechHost must refresh status off @MainActor",
    )

    # 52. Chat feedback & preference learning invariants (falsifiable AST & structured checks, §6)
    chat_feedback_py = read("Apps/MacApp/Context/chat_feedback.py")
    chat_feedback_sources_py = read("Apps/MacApp/Context/chat_feedback_sources.py")
    chat_feedback_store_py = read("Apps/MacApp/Context/chat_feedback_store.py")
    daily_review_py = read("Apps/MacApp/Context/daily_review.py")
    life_context_py = read("Apps/MacApp/Context/life_context.py")
    agy_gw_py = read("Apps/MacApp/Runtime/backends/agy/gateway.py")
    sa_sessions_ts = read("Vendor/SuperAgent/src/app/sessions.ts")
    sa_index_js = read("Vendor/SuperAgent/lib/index.js")
    android_conv_store = read("Apps/AndroidApp/app/src/main/java/com/momoagent/android/remote/ConversationStore.kt")
    android_bridge_js = read("Apps/AndroidApp/app/src/main/assets/chat/android-bridge.js")

    hot_files = {"USER.md", "MEMORY.md", "MIND.md", "PROACTIVE_PREFERENCES.md", "LEARNINGS.md"}
    hot_files_upper = {f.upper() for f in hot_files}
    life_hot = _ast_extract_assigned_string_set(life_context_py, "hot_injected")
    agy_core_specs = _ast_extract_assigned_string_set(agy_gw_py, "core_specs", func_name="_read_memory_snapshot_parts")
    agy_ordered_names = _ast_extract_assigned_string_set(agy_gw_py, "ordered_names", func_name="_read_memory_snapshot_parts")
    sa_ts_read, sa_ts_excl = _extract_js_momo_memory_hot_files(sa_sessions_ts)
    sa_js_read, sa_js_excl = _extract_js_momo_memory_hot_files(sa_index_js)
    check(
        life_hot is not None
        and agy_core_specs is not None
        and agy_ordered_names is not None
        and hot_files.issubset(life_hot)
        and hot_files.issubset(agy_core_specs)
        and hot_files.issubset(agy_ordered_names)
        and hot_files.issubset(sa_ts_read)
        and hot_files_upper.issubset(sa_ts_excl)
        and hot_files.issubset(sa_js_read)
        and hot_files_upper.issubset(sa_js_excl),
        "Hot-injected core memory file list (USER.md, MEMORY.md, MIND.md, PROACTIVE_PREFERENCES.md, LEARNINGS.md) must remain aligned in AST/code across life_context.py, agy/gateway.py, and Vendor/SuperAgent/{src/app/sessions.ts,lib/index.js}",
    )
    for violation in _find_list_learned_preferences_read_only_violations(
        chat_feedback_store_py,
        daily_review_py,
        chat_feedback_py,
    ):
        FAILURES.append(f"Learned preferences read-only / single-writer invariant: {violation}")
    life_pulse_py = read("Apps/MacApp/Context/life_pulse.py")
    memory_review_py = read("Apps/MacApp/Context/memory_review.py")
    morning_briefing_py = read("Apps/MacApp/Context/morning_briefing.py")
    for violation in _find_proactive_preferences_budget_violations(
        chat_feedback_sources_py,
        chat_feedback_store_py,
        agy_gw_py,
        sa_sessions_ts=sa_sessions_ts,
        sa_index_js=sa_index_js,
        life_pulse_py=life_pulse_py,
        memory_review_py=memory_review_py,
        morning_briefing_py=morning_briefing_py,
    ):
        FAILURES.append(f"PROACTIVE_PREFERENCES.md budget parity: {violation}")

    ignored_bridge_events, has_android_platform = _extract_js_ignored_events(android_bridge_js)
    check(
        "coerceInputValues = true" in android_agent_api
        and "coerceInputValues = true" in android_conv_store
        and has_android_platform
        and {"bubbleRegions", "pressedBubble", "syncEntryScroll"}.issubset(ignored_bridge_events),
        "Android client: AgentApi/ConversationStore Json must enable coerceInputValues = true and android-bridge.js must mark data-platform='android' and filter iOS-only bridge events in IGNORED_EVENTS",
    )
    for asset_name in ("chat-core.js", "chat.js", "chat.css", "chat-localization.js"):
        ios_asset = read(f"Apps/iPhoneApp/Features/Assistant/Rendering/Web/{asset_name}")
        android_asset = read(f"Apps/AndroidApp/app/src/main/assets/chat/{asset_name}")
        check(
            ios_asset == android_asset,
            f"WebView chat asset parity violated: Apps/AndroidApp/app/src/main/assets/chat/{asset_name} drifted from iOS Web/{asset_name}",
        )
    try:
        sa_gw_ast = ast.parse(gateway_py, filename="superagent_gateway.py")
        agy_gw_ast = ast.parse(agy_gw_py, filename="backends/agy/gateway.py")
        check(
            _ast_module_var_has_true_flag(sa_gw_ast, "CAPABILITIES", "chat_feedback")
            and _ast_method_features_has_true_flag(sa_gw_ast, "SuperAgentGateway", "handle_capabilities", "chat_feedback")
            and _ast_method_features_has_true_flag(agy_gw_ast, "AgyGateway", "handle_capabilities", "chat_feedback"),
            "superagent_gateway.py & backends/agy/gateway.py: CAPABILITIES, SuperAgentGateway.handle_capabilities, and AgyGateway.handle_capabilities must all declare chat_feedback=True",
        )
    except SyntaxError as exc:
        FAILURES.append(f"gateway capabilities AST invariant check failed with syntax error: {exc}")

    # 53. PhoneRemoteAgent background delivery gate & offline-schedule parity (prevents dead `.ready` checks in BGTask)
    for violation in _find_phone_background_delivery_violations(phone_remote):
        FAILURES.append(f"Phone background delivery contract: {violation}")

    # 54. Repo-wide Swift `TransientTransportError` predicate check & Swift/Kotlin scoped `"access_denied"` check
    for client_root, ext in (
        (ROOT / "Apps", "*.swift"),
        (ROOT / "Packages", "*.swift"),
        (ROOT / "Apps" / "AndroidApp" / "app" / "src" / "main", "*.kt"),
    ):
        if not client_root.is_dir():
            continue
        for src_file in sorted(client_root.rglob(ext)):
            if ".build" in src_file.parts or "Tests" in src_file.parts:
                continue
            rel_path = src_file.relative_to(ROOT).as_posix()
            text = src_file.read_text(encoding="utf-8")
            if ext == "*.swift":
                for violation in _find_transient_transport_error_misuse_violations(text, rel_path):
                    FAILURES.append(f"TransientTransportError misuse: {violation}")
            for violation in _find_unscoped_access_denied_violations(text, rel_path):
                FAILURES.append(f"Cross-runtime access_denied status guard: {violation}")

    # 55. Cross-platform chat.js notification focus must use guarded entry scroll (`guardEntry = true`)
    for rel_chat_js in (
        "Apps/iPhoneApp/Features/Assistant/Rendering/Web/chat.js",
        "Apps/AndroidApp/app/src/main/assets/chat/chat.js",
    ):
        for violation in _find_notification_focus_unguarded_violations(read(rel_chat_js), rel_chat_js):
            FAILURES.append(f"Notification focus entry guard: {violation}")

    # 56. Apple *.xcstrings localization catalog integrity, English coverage & printf placeholder parity
    for violation in _find_apple_xcstrings_violations(ROOT):
        FAILURES.append(f"Apple xcstrings parity: {violation}")

    # 57. Cross-platform per-message attachment count limit parity (Mac Python == Swift == Kotlin == 9)
    for violation in _find_attachment_count_limit_parity_violations(ROOT):
        FAILURES.append(f"Attachment count limit parity: {violation}")

    # 58. Chat outbox disconnect recovery: cancellable attachment uploads, background outbox draining,
    #     long-foreground breakDERP coalescing, and privacy-safe outbox diagnostics summary
    settings_view = read("Apps/iPhoneApp/Features/Settings/SettingsView.swift")
    desktop_conn = read("Apps/MacApp/Desktop/DesktopModelConnection.swift")
    for violation in _find_chat_outbox_recovery_violations(
        remote_store, phone_remote, embedded_tailnet, settings_view, desktop_conn
    ):
        FAILURES.append(f"Chat outbox recovery contract: {violation}")

    # 59. Dream location timeline sensor parity, progressive convergence, and general anti-population-prior discipline
    personal_ctx_py = read("Apps/MacApp/Context/personal_context.py")
    for violation in _find_dream_location_timeline_parity_violations(
        daily_py, personal_ctx_py, sa_rt
    ):
        FAILURES.append(f"Dream location timeline & prior discipline: {violation}")

    # 60. Recording summary single canonical speaker-independent identity & revision-checked slicing
    rec_summary_py = read("Apps/MacApp/Context/recording_summary.py")
    ctx_store_py = read("Apps/MacApp/Context/context_store.py")
    life_ill_py = read("Apps/MacApp/Context/life_illustrations.py")
    for violation in _find_recording_summary_identity_violations(rec_summary_py, ctx_store_py, life_ill_py):
        FAILURES.append(f"Recording summary canonical identity: {violation}")

    # 61. Conversation message/event-log migration parity (`messages` bulk rewrites must reconcile `conversation_events`)
    conv_store_py = read("Apps/MacApp/Runtime/conversation_store.py")
    for violation in _find_conversation_events_migration_parity_violations(conv_store_py):
        FAILURES.append(f"Conversation message/event-log migration parity: {violation}")

    # 62. Attachment preview large-payload hygiene, honest loading/failure UI, and macOS Story dark-mode chrome
    agent_attachment_swift = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/AgentAttachment.swift")
    attachment_presentation_swift = read("Apps/ClientUI/AttachmentPresentation.swift")
    android_viewer_path = ROOT / "Apps/AndroidApp/app/src/main/java/com/momoagent/android/ui/AttachmentViewer.kt"
    android_attachment_viewer_kt = android_viewer_path.read_text(encoding="utf-8") if android_viewer_path.is_file() else None
    for violation in _find_attachment_preview_hygiene_violations(
        agent_attachment_swift, attachment_presentation_swift, android_attachment_viewer_kt
    ):
        FAILURES.append(f"Attachment preview hygiene: {violation}")

    # 63. Mobile recording summary offline disk caching & proactive incremental sync across Mac/iPhone/Android
    summary_client_swift = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/RecordingSummaryClient.swift")
    timeline_model_swift = read("Apps/iPhoneApp/Features/Library/TimelineModel.swift")
    android_ctx_store_kt = read("Apps/AndroidApp/app/src/main/java/com/momoagent/android/remote/ContextStore.kt")
    android_vm_kt = read("Apps/AndroidApp/app/src/main/java/com/momoagent/android/ui/AppViewModel.kt")
    for violation in _find_mobile_summary_cache_sync_violations(
        rec_summary_py,
        ctx,
        access,
        rtc_transport_py,
        diag,
        summary_client_swift,
        rec_summaries,
        timeline_model_swift,
        phone_remote,
        android_ctx_store_kt,
        android_vm_kt,
    ):
        FAILURES.append(f"Mobile recording summary cache & sync: {violation}")

    # 64. Today Todo provenance, PROACTIVE_PREFERENCES.md full-budget parity, and scoped direct-rule guardrails
    todo_learning_py = read("Apps/MacApp/Context/todo_learning.py")
    connectors_py = read("Apps/MacApp/Context/connectors.py")
    for violation in _find_todo_learning_provenance_violations(
        todo_learning_py, chat_feedback_py, connectors_py
    ):
        FAILURES.append(f"Today Todo provenance & learning loop: {violation}")

    # 65. Resumable chat attachment upload parity, foreground PhoneContextDelivery separation, and >32 KiB no-blind-retry guard
    relay_access_py = read("Apps/MacApp/Access/relay_access.py")
    native_relay_swift = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/NativeRelayHost.swift")
    phone_context_delivery_swift = read("Apps/iPhoneApp/Features/RemoteAgent/PhoneContextDelivery.swift")
    tailnet_transport_swift = read("Apps/ClientUI/Network/EmbeddedTailnetTransport.swift")
    for violation in _find_resumable_attachment_and_fg_delivery_violations(
        gateway_py, access, relay_access_py, native_relay_swift,
        phone_remote, phone_context_delivery_swift, tailnet_transport_swift,
    ):
        FAILURES.append(f"Resumable attachment & foreground delivery hygiene: {violation}")

    # 66. Watch UI-test state isolation: every Watch persisted preference must reset on new `MOMO_WATCH_TEST_RUN_ID`
    watch_app_root = ROOT / "Apps/WatchApp"
    watch_sources = {
        swift_file.relative_to(ROOT).as_posix(): swift_file.read_text(encoding="utf-8")
        for swift_file in sorted(watch_app_root.rglob("*.swift"))
        if ".build" not in swift_file.parts and "Tests" not in swift_file.parts
    }
    watch_composition_swift = read("Apps/WatchApp/Bootstrap/WatchComposition.swift")
    for violation in _find_watch_test_run_defaults_isolation_violations(watch_sources, watch_composition_swift):
        FAILURES.append(f"Watch UI-test defaults isolation: {violation}")

    # 67. Watch CaptureView observation isolation: never read 10 Hz captureMeter.history directly in CaptureView
    watch_capture_view = read("Apps/WatchApp/Features/Capture/CaptureView.swift")
    for violation in _find_watch_capture_observation_isolation_violations(watch_capture_view):
        FAILURES.append(f"Watch CaptureView observation isolation: {violation}")

    # 68. macOS composer image/file drag-and-drop overlay (ahead of NSTextField field editor & WKWebView) and paste
    chat_renderer_swift = read("Apps/ClientUI/ChatRendererView.swift")
    desktop_views_swift = read("Apps/MacApp/Desktop/DesktopViews.swift")
    mac_app_swift = read("Apps/MacApp/Desktop/MoMoAgentMacApp.swift")
    for violation in _find_mac_composer_attachment_violations(
        client_controls,
        composer_surface,
        chat_renderer_swift,
        desktop_views_swift,
        mac_app_swift,
    ):
        FAILURES.append(f"macOS composer attachments: {violation}")

    # 69. Cross-platform Android chat WebView bridge emitter <-> consumer parity (prevents dead !isAndroidPlatform() gates)
    android_chat_screen_kt = read("Apps/AndroidApp/app/src/main/java/com/momoagent/android/ui/ChatScreen.kt")
    for violation in _find_android_chat_bridge_feature_parity_violations(
        chat_js, android_bridge_js, android_chat_screen_kt
    ):
        FAILURES.append(f"Android chat bridge parity: {violation}")

    # 70. Gateway shutdown lifecycle hygiene (cancel every tracked _*_task, signal _*_stop, lock-guard shared to_thread state)
    for violation in _find_gateway_shutdown_hygiene_violations(gateway_py, agy_gw_py):
        FAILURES.append(f"Gateway shutdown hygiene: {violation}")

    # 71. Fundamental mobile chat delivery invariants:
    #     - Go TsnetMoMoWake runs STUN (restun) async and never blocks soft wake
    #     - Single direct-FFI EmbeddedTailnet (no dead TailnetChunkStream/connectedSession loopback bridge,
    #       no external URLSession HomeDERPHealthPolicy poller), unified 1.5s wake/idle hedge, and TransportPriorityGate
    #     - Strict CQRS pure-read GET /v1/life-illustrations/manifest (zero synchronous reconcile on GET)
    #     - Persisted memory delta manifests (.memory-revision-index.json) without full-cache wipe
    #     - Dual-side Tailnet route/link/wake observability in diagnostics bundles
    momo_memory_py = read("Apps/MacApp/Context/momo_memory.py")
    diag_bundle_py = read("Apps/MacApp/Runtime/diagnostics_bundle.py")
    priority_gate_swift = read("Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient/TransportPriorityGate.swift")
    for violation in _find_mobile_chat_delivery_fundamentals_violations(
        momo_bridge,
        embedded_tailnet,
        tailnet_transport_swift,
        relay_transport,
        priority_gate_swift,
        phone_runtime,
        ctx,
        momo_memory_py,
        diag_bundle_py,
        diag,
    ):
        FAILURES.append(f"Mobile chat delivery fundamentals: {violation}")

    # 72. Interactive speaker tagging & guest claim async rematch parity + per-source refresh transactions
    vp_store_py = read("Apps/MacApp/Context/voiceprint_store.py")
    desktop_model_swift = read("Apps/MacApp/Desktop/DesktopModel.swift")
    desktop_audio_player_swift = read("Apps/MacApp/Desktop/DesktopAudioPlayer.swift")
    desktop_voiceprints_swift = read("Apps/MacApp/Desktop/DesktopVoiceprints.swift")
    iphone_speaker_menu_swift = read("Apps/iPhoneApp/Features/RecordingDetail/SpeakerFeedbackMenu.swift")
    iphone_speaker_profiles_swift = read("Apps/iPhoneApp/Features/Settings/SpeakerProfilesView.swift")
    for violation in _find_voiceprint_async_rematch_and_per_source_txn_violations(
        ctx_store,
        vp_store_py,
        ctx,
        desktop_model_swift,
        desktop_audio_player_swift,
        desktop_voiceprints_swift,
        iphone_speaker_menu_swift,
        iphone_speaker_profiles_swift,
    ):
        FAILURES.append(f"Voiceprint async rematch & per-source transaction hygiene: {violation}")

    # Direct-capture audio safety & declarative CaptureLease handoff invariants
    earphone_route_swift = read("Apps/iPhoneApp/Platform/EarphoneAudioRoute.swift")
    earphone_runtime_swift = read("Apps/iPhoneApp/Application/EarphoneCapture/EarphoneCaptureRuntime.swift")
    control_inbox_swift = read("Apps/Shared/ControlInbox.swift")
    capture_lease_swift = read("Packages/MoMoAgentKit/Sources/MoMoContracts/Transfer/CaptureLease.swift")
    recording_status_swift = read("Packages/MoMoAgentKit/Sources/MoMoRecording/Ledger/RecordingStatus.swift")
    phone_runtime_swift = read("Apps/iPhoneApp/Bootstrap/PhoneRuntime.swift")
    for violation in _find_direct_capture_safety_violations(
        earphone_route_swift,
        earphone_runtime_swift,
        control_inbox_swift,
        capture_lease_swift,
        recording_status_swift,
        phone_runtime_swift,
    ):
        FAILURES.append(f"Direct-capture audio & CaptureLease safety: {violation}")

    # 73. Custom notification sound (momo_notify.caf) single-source parity across iOS, Mac, and APNs gateways
    for violation in _find_custom_notification_sound_violations(
        ROOT / "Apps/iPhoneApp/Resources/momo_notify.caf",
        project_yml,
        pbxproj,
        read("Apps/MacApp/Desktop/DesktopNotifications.swift"),
        read("Services/NotificationGateway/gateway.py"),
        read("Services/NotificationGateway/cloudflare/worker.js"),
    ):
        FAILURES.append(f"Custom notification sound parity: {violation}")

    # 74. Remote client route allowlist parity (Swift MoMoAgentClient + Android AgentApi <-> rtc_transport.permitted_route)
    #     and dynamic prefix observability bijection (access_server._LOGGED_PREFIXES <-> TailnetDiagnostics.category)
    swift_client_root = ROOT / "Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient"
    swift_client_sources = {
        swift_file.name: swift_file.read_text(encoding="utf-8")
        for swift_file in sorted(swift_client_root.glob("*.swift"))
    }
    for violation in _find_remote_route_allowlist_and_prefix_observability_violations(
        swift_client_sources,
        android_agent_api,
        rtc_transport_py,
        access,
        diag,
    ):
        FAILURES.append(f"Remote route allowlist & prefix observability parity: {violation}")

    # 75. Recording summary 37 concrete SF Symbols whitelist parity (Python <-> Swift ClientUI)
    transcript_components_swift = read("Apps/ClientUI/TranscriptComponents.swift")
    for violation in _find_summary_icon_whitelist_parity_violations(
        rec_summary_py,
        transcript_components_swift,
    ):
        FAILURES.append(f"Recording summary icon whitelist parity: {violation}")

    if FAILURES:
        print(f"FAIL: {len(FAILURES)} architecture invariant(s) violated:", file=sys.stderr)
        for item in FAILURES:
            print(f"  - {item}", file=sys.stderr)
        return 1

    print("PASS: all MoMo Agent architecture invariants verified")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

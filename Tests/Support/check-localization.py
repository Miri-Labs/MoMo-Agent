"""Validate all four languages, interpolation arguments and extracted native UI keys."""
import argparse
import json
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
CATALOG = ROOT / "Packages/MoMoAgentKit/Sources/MoMoContracts/Resources/Localizable.xcstrings"
LANGUAGES = {"zh-Hans", "en", "ja", "ko"}
PRINTF = re.compile(r"%(?:(\d+)\$)?[-+#0 ]*(?:\d+)?(?:\.\d+)?(@|arg|lld|llu|ld|lu|d|u|lf|f)")
CJK = re.compile(r"[\u3400-\u9fff]")


def normalize(key):
    return PRINTF.sub("%@", key.replace("%%", "%"))


def parsed_arguments(value):
    value = value.replace("%%", "")
    return [(int(match[1]) if match[1] else None, match[2]) for match in PRINTF.finditer(value)]


def validate_printf_arguments(key, value, language):
    src = parsed_arguments(key)
    dst = parsed_arguments(value)
    if not src and not dst:
        return
    src_has_pos = any(pos is not None for pos, _ in src)
    src_has_seq = any(pos is None for pos, _ in src)
    dst_has_pos = any(pos is not None for pos, _ in dst)
    dst_has_seq = any(pos is None for pos, _ in dst)
    assert not (src_has_pos and src_has_seq), (key, language, "mixed positional/non-positional in key")
    assert not (dst_has_pos and dst_has_seq), (key, language, "mixed positional/non-positional in translation")
    if src_has_pos:
        expected_by_index = {pos: spec for pos, spec in src}
    else:
        expected_by_index = {idx: spec for idx, (_, spec) in enumerate(src, start=1)}
    if dst_has_pos:
        actual_by_index = {}
        for pos, spec in dst:
            assert pos not in actual_by_index, (key, language, f"duplicate positional argument %{pos}$")
            actual_by_index[pos] = spec
        assert actual_by_index == expected_by_index, (key, language, "positional native arguments mismatch", expected_by_index, actual_by_index)
    else:
        actual_by_index = {idx: spec for idx, (_, spec) in enumerate(dst, start=1)}
        assert actual_by_index == expected_by_index, (key, language, "ordered native arguments mismatch", expected_by_index, actual_by_index)


def validate_catalog(path):
    catalog = json.loads(path.read_text())
    for key, entry in catalog["strings"].items():
        assert LANGUAGES <= entry["localizations"].keys(), (path, key, "missing language")
        for language in LANGUAGES:
            unit = entry["localizations"][language]["stringUnit"]
            assert unit["state"] == "translated" and unit["value"], (path, key, language)
            # Named JS arguments may move, but no argument may disappear or appear twice.
            assert sorted(re.findall(r"\{\d+\}", key)) == sorted(re.findall(r"\{\d+\}", unit["value"])), (key, language, "JS arguments")
            if path.name == "Localizable.xcstrings":
                validate_printf_arguments(key, unit["value"], language)
    return catalog


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--catalog-only", action="store_true",
                        help="Validate string catalogs and InfoPlist files without running macOS xcstringstool extract.")
    parser.add_argument("--compiled-directory", type=Path,
                        help="Also check exact compiler-emitted format keys in a DerivedData directory.")
    options = parser.parse_args()
    catalog = validate_catalog(CATALOG)
    info_plists = [
        ROOT / "Apps/iPhoneApp/Resources/InfoPlist.xcstrings",
        ROOT / "Apps/WatchApp/Resources/InfoPlist.xcstrings",
        ROOT / "Apps/MacApp/Desktop/InfoPlist.xcstrings",
    ]
    for info_plist in info_plists:
        validate_catalog(info_plist)
    normalized_keys = {normalize(key) for key in catalog["strings"]}
    if not options.catalog_only:
        source_folders = [
            "Apps",
            "Packages/MoMoAgentKit/Sources",
            "Packages/MoMoAgentAgentClient/Sources",
            "Packages/MoMoMacSpeech/Sources",
            "Packages/MoMoAgentWeb/Sources",
        ]
        sources = [path for folder in source_folders
                   for path in (ROOT / folder).rglob("*.swift") if "UITest" not in path.name]
        temporary_root = ROOT / "tmp_agent_output"
        temporary_root.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="localization-audit-", dir=temporary_root) as temporary:
            subprocess.run(["xcrun", "xcstringstool", "extract", "--modern-localizable-strings", "--SwiftUI",
                            *map(str, sources), "--output-directory", temporary], check=True, capture_output=True)
            missing = set()
            for file in Path(temporary).glob("*.stringsdata"):
                data = json.loads(file.read_text())
                for item in data.get("tables", {}).get("Localizable", []):
                    key = item["key"]
                    if CJK.search(key) and normalize(key) not in normalized_keys:
                        missing.add(key)
            for native_chat in [
                ROOT / "Apps/ClientUI/NativeChatModel.swift",
                ROOT / "Apps/ClientUI/NativeChatViews.swift",
            ]:
                if native_chat.is_file():
                    text = native_chat.read_text()
                    for match in re.findall(r'\bV?L\(\s*"([^"]+)"', text):
                        if CJK.search(match):
                            candidate = re.sub(r'\\\([^)]+\)', '%@', match)
                            if normalize(candidate) not in normalized_keys:
                                missing.add(match)
            assert not missing, "Untranslated native keys:\n" + "\n".join(sorted(missing))
    if options.compiled_directory:
        records = 0
        missing = set()
        for file in options.compiled_directory.rglob("*.stringsdata"):
            if any("Tests.build" in part for part in file.parts):
                continue
            data = json.loads(file.read_text())
            for item in data.get("tables", {}).get("Localizable", []):
                key = item["key"]
                if CJK.search(key):
                    records += 1
                    if key not in catalog["strings"]:
                        missing.add(key)
        assert records, "No compiled native localization keys found."
        assert not missing, "Missing exact compiled keys:\n" + "\n".join(sorted(missing))
        print(f"PASS {records} exact compiled native keys, including interpolation types")
    print(f"PASS {len(catalog['strings'])} catalog entries in four languages, permission text, placeholders and native key coverage")


if __name__ == "__main__":
    main()

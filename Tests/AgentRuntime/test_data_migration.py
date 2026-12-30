"""Tests for Apps/MacApp/Runtime/data_migration.py and momo_agent.py migration CLI."""
from __future__ import annotations

import io
import json
import os
from pathlib import Path
import sqlite3
import stat
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
RUNTIME_DIR = ROOT / "Apps/MacApp/Runtime"
if str(RUNTIME_DIR) not in sys.path:
    sys.path.insert(0, str(RUNTIME_DIR))

import data_migration  # noqa: E402
import momo_agent  # noqa: E402


def _make_sample_agent_dir(base: Path, *, config_as_yaml: bool = False) -> Path:
    data = base / "Agent"
    momo_agent.initialize(data, port=8775)
    # Move default profile/ to legacy hermes/ layout to exercise real Mac installations.
    hermes = data / "hermes"
    (data / "profile").rename(hermes)
    if config_as_yaml:
        (hermes / "config.yaml").write_text(
            "search:\n"
            "  provider: parallel # web search comment\n"
            "tts:\n"
            "  default: nova\n"
            "model:\n"
            "  provider: agy # inline comment\n"
            "  default: gemini-4-neon-high\n"
            "terminal:\n"
            f'  cwd: "{data}/workspace"\n'
            f"  root: {data}\n",
            encoding="utf-8",
        )
    else:
        cfg = {
            "model": {"provider": "agy", "default": "gemini-4-neon-high"},
            "terminal": {"cwd": str(data / "workspace")},
            "mcp_servers": {
                "momo_context": {
                    "env": {
                        "MOMO_CONTEXT_DIRECTORY": str(data / "context"),
                        "UNRELATED": "/Applications/MoMo Agent.app",
                    }
                }
            },
        }
        (hermes / "config.yaml").write_text(json.dumps(cfg, indent=2) + "\n", encoding="utf-8")
    os.chmod(hermes / "config.yaml", 0o600)
    (hermes / ".env").write_text("SECRET_KEY=demo-value\n", encoding="utf-8")
    os.chmod(hermes / ".env", 0o600)
    (hermes / "memories").mkdir(parents=True, exist_ok=True)
    (hermes / "memories/MEMORY.md").write_text("# Memory\nUser prefers tea.\n", encoding="utf-8")
    (hermes / "memories/daily.log").write_text("user memory note\n", encoding="utf-8")
    os.symlink("hermes/memories", data / "memories")
    (hermes / "cache").mkdir(parents=True, exist_ok=True)
    (hermes / "cache/stale.bin").write_bytes(b"cache-bytes")
    (hermes / "logs").mkdir(parents=True, exist_ok=True)
    (hermes / "logs/old.log").write_text("old log", encoding="utf-8")

    # Core context + audio + speech models + connectors + tailscale + access + superagent bridge.
    (data / "context/audio").mkdir(parents=True, exist_ok=True)
    (data / "context/audio/clip1.m4a").write_bytes(b"FAKEAUDIO" * 128)
    (data / "models/speech-coreml-v1").mkdir(parents=True, exist_ok=True)
    (data / "models/speech-coreml-v1/weights.bin").write_bytes(b"MODELDATA" * 64)
    (data / "connectors").mkdir(parents=True, exist_ok=True)
    (data / "connectors/config.json").write_text('{"feishu":{"open_id":"ou_123"}}\n', encoding="utf-8")
    (data / "tailscale").mkdir(parents=True, exist_ok=True)
    (data / "tailscale/tailscaled.state").write_text('{"node":"secret-state"}\n', encoding="utf-8")
    (data / "tailscale/node-name").write_text("momo-mac-abc123", encoding="utf-8")
    (data / "tailscale/tailscaled.log1.txt").write_text("noisy go log", encoding="utf-8")
    (data / "push-gateway.json").write_text('{"credential":"m1_test"}\n', encoding="utf-8")
    (data / "runtime/transcript-reading.json").write_text('{"early_transcript_hour":8}\n', encoding="utf-8")
    (data / "superagent/state").mkdir(parents=True, exist_ok=True)
    (data / "superagent/state/momo-bridge.json").write_text('{"token":"bridge-secret"}\n', encoding="utf-8")
    (data / "superagent/state/momo-cli").write_text("#!/bin/sh\n", encoding="utf-8")

    # Excluded caches / machine-local files.
    (data / "agy/worktrees/wt1").mkdir(parents=True, exist_ok=True)
    (data / "agy/worktrees/wt1/blob.bin").write_bytes(b"worktree")
    (data / "agy/bin").mkdir(parents=True, exist_ok=True)
    (data / "agy/bin/momo-cli").write_text("#!/bin/sh\n", encoding="utf-8")
    (data / "runtime/venv/bin").mkdir(parents=True, exist_ok=True)
    (data / "runtime/venv/bin/python").write_text("fake", encoding="utf-8")
    (data / "runtime/bytecode").mkdir(parents=True, exist_ok=True)
    (data / "runtime/bytecode/mod.pyc").write_bytes(b"pyc")
    (data / "runtime/prepared.json").write_text('{"source":"/old"}\n', encoding="utf-8")
    (data / "runtime/prepared-before-1.0.json").write_text("{}\n", encoding="utf-8")
    (data / "runtime/desktop-momo_agent.log").write_text("runtime log\n", encoding="utf-8")
    (data / "runtime/desktop-momo_agent.pid").write_text('{"pid":99999}\n', encoding="utf-8")
    (data / "runtime/agent.lock").write_text("", encoding="utf-8")
    (data / "life-illustrations-cache").mkdir(parents=True, exist_ok=True)
    (data / "life-illustrations-cache/thumb.png").write_bytes(b"thumb")
    (data / ".DS_Store").write_bytes(b"ds")

    # Paired devices SQLite DB + access secrets.
    (data / "access").mkdir(parents=True, exist_ok=True)
    (data / "access/phone-link.log.1").write_text("rotated", encoding="utf-8")
    (data / "access/provider.json").write_text('{"provider":"embedded","registration_key":"rk"}\n', encoding="utf-8")
    (data / "access/relay-room1.json").write_text('{"room":"secret"}\n', encoding="utf-8")
    (data / "access/service.lock").write_text("", encoding="utf-8")
    dev_con = sqlite3.connect(str(data / "access/devices.sqlite3"))
    dev_con.execute("PRAGMA journal_mode=WAL")
    dev_con.execute("CREATE TABLE devices(id TEXT PRIMARY KEY, state TEXT)")
    dev_con.execute("INSERT INTO devices VALUES('phone-1', 'approved')")
    dev_con.commit()
    dev_con.close()

    # Non-SQLite .db file outside USER_CONTENT_ROOTS (e.g., skill data fixture) must export cleanly as raw file.
    (hermes / "skills/demo").mkdir(parents=True, exist_ok=True)
    (hermes / "skills/demo/data.db").write_text("non-sqlite skill db\n", encoding="utf-8")

    # User files in workspace/ (including .lock, .log, .tmp, -journal, plain-text .db + sidecar, truncated sqlite).
    (data / "workspace/note.txt").write_text("hello", encoding="utf-8")
    (data / "workspace/uv.lock").write_text("version = 1\n", encoding="utf-8")
    (data / "workspace/build.log").write_text("ok\n", encoding="utf-8")
    (data / "workspace/notes.tmp").write_text("draft\n", encoding="utf-8")
    (data / "workspace/travel-journal").write_text("day 1\n", encoding="utf-8")
    (data / "workspace/not-sqlite.db").write_text("plain text fixture\n", encoding="utf-8")
    (data / "workspace/not-sqlite.db-wal").write_text("keep non-sqlite sibling\n", encoding="utf-8")
    (data / "workspace/corrupt_fixture.sqlite").write_bytes(b"SQLite format 3\x00not-a-valid-db")

    # Internal relative symlink (kept), lexically escaping symlink (excluded), and external symlink (excluded).
    os.symlink("note.txt", data / "workspace/note-link.txt")
    os.symlink("../../Agent/workspace/note.txt", data / "workspace/lexical-escape.txt")
    outside = base / "outside-secret.txt"
    outside.write_text("do-not-export", encoding="utf-8")
    os.symlink(str(outside), data / "workspace/escape-link.txt")
    return data


def _build_custom_tar(path: Path, members: list[tuple[tarfile.TarInfo, bytes | None]]) -> None:
    with tarfile.open(path, mode="w") as tar:
        for info, payload in members:
            if payload is not None:
                info.size = len(payload)
                tar.addfile(info, io.BytesIO(payload))
            else:
                tar.addfile(info)


class DataMigrationTests(unittest.TestCase):
    def test_round_trip_with_live_wal_sqlite_user_files_and_exclusions(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src_parent = root / "old_user"
            dst_parent = root / "new_user"
            src_parent.mkdir()
            dst_parent.mkdir()
            src = _make_sample_agent_dir(src_parent)

            # Create live WAL SQLite DBs (runtime + workspace) with active WAL held open during export.
            ctx_db = src / "context/context.sqlite"
            live_con = sqlite3.connect(str(ctx_db))
            live_con.execute("PRAGMA journal_mode=WAL")
            live_con.execute("PRAGMA wal_autocheckpoint=0")
            live_con.execute("CREATE TABLE notes(id INTEGER PRIMARY KEY, body TEXT)")
            live_con.execute("INSERT INTO notes VALUES(1, 'committed-wal-row')")
            live_con.commit()
            self.assertTrue((src / "context/context.sqlite-wal").stat().st_size > 0)

            ws_db = src / "workspace/project.sqlite"
            ws_con = sqlite3.connect(str(ws_db))
            ws_con.execute("PRAGMA journal_mode=WAL")
            ws_con.execute("PRAGMA wal_autocheckpoint=0")
            ws_con.execute("CREATE TABLE items(name TEXT)")
            ws_con.execute("INSERT INTO items VALUES('ws-live-wal-item')")
            ws_con.commit()
            self.assertTrue((src / "workspace/project.sqlite-wal").stat().st_size > 0)
            # Record pre-export sidecar state so export_backup is proven not to pollute cleanly-closed WAL DBs.
            dev_wal_before = (src / "access/devices.sqlite3-wal").exists()
            dev_shm_before = (src / "access/devices.sqlite3-shm").exists()

            try:
                est = data_migration.estimate_export(src)
                self.assertGreater(est["core_bytes"], 0)
                self.assertGreater(est["audio_bytes"], 0)
                self.assertGreater(est["models_bytes"], 0)
                self.assertEqual(est["total_bytes"], est["core_bytes"] + est["audio_bytes"] + est["models_bytes"])

                archive = root / "momo-export.momobackup"
                events: list[dict] = []
                export_res = data_migration.export_backup(
                    src,
                    archive,
                    include_audio=True,
                    include_models=True,
                    app_version="1.2.3",
                    progress=events.append,
                )
            finally:
                ws_con.close()
                live_con.close()

            # Source cleanly-closed WAL DB must not gain stray sidecars during export.
            self.assertEqual((src / "access/devices.sqlite3-wal").exists(), dev_wal_before)
            self.assertEqual((src / "access/devices.sqlite3-shm").exists(), dev_shm_before)
            # Source non-sqlite sibling must remain completely untouched on disk.
            self.assertEqual((src / "workspace/not-sqlite.db-wal").read_text(encoding="utf-8"), "keep non-sqlite sibling\n")

            self.assertEqual(export_res["status"], "exported")
            self.assertGreaterEqual(export_res["sqlite_count"], 2)
            self.assertEqual(stat.S_IMODE(archive.stat().st_mode), 0o600)
            self.assertEqual(events[0]["phase"], "scanning")
            self.assertEqual(events[-1]["phase"], "done")
            self.assertEqual(list(root.glob("*.partial")), [])

            manifest = data_migration.inspect_backup(archive)
            self.assertEqual(manifest["schema_version"], 1)
            self.assertEqual(manifest["app_version"], "1.2.3")
            self.assertEqual(manifest["day_start_hour"], 8)
            self.assertFalse(manifest["encrypted"])

            dst = dst_parent / "Agent"
            import_res = data_migration.import_backup(dst, archive)
            self.assertEqual(import_res["status"], "imported")
            self.assertIsNone(import_res["backup_path"])
            self.assertEqual(import_res["rewritten_configs"], 1)
            self.assertTrue(import_res["has_paired_devices"])
            self.assertTrue(import_res["has_tailscale_state"])
            self.assertEqual(import_res["day_start_hour"], 8)

            # Audio and speech models explicitly verified byte-for-byte.
            self.assertEqual((dst / "context/audio/clip1.m4a").read_bytes(), b"FAKEAUDIO" * 128)
            self.assertEqual((dst / "models/speech-coreml-v1/weights.bin").read_bytes(), b"MODELDATA" * 64)

            # Non-SQLite .db outside USER_CONTENT_ROOTS and user files inside workspace/ & hermes/memories/ must ALL survive.
            self.assertEqual((dst / "hermes/skills/demo/data.db").read_text(encoding="utf-8"), "non-sqlite skill db\n")
            self.assertEqual((dst / "workspace/uv.lock").read_text(encoding="utf-8"), "version = 1\n")
            self.assertEqual((dst / "workspace/build.log").read_text(encoding="utf-8"), "ok\n")
            self.assertEqual((dst / "workspace/notes.tmp").read_text(encoding="utf-8"), "draft\n")
            self.assertEqual((dst / "workspace/travel-journal").read_text(encoding="utf-8"), "day 1\n")
            self.assertEqual((dst / "workspace/not-sqlite.db").read_text(encoding="utf-8"), "plain text fixture\n")
            self.assertEqual((dst / "workspace/not-sqlite.db-wal").read_text(encoding="utf-8"), "keep non-sqlite sibling\n")
            self.assertEqual((dst / "workspace/corrupt_fixture.sqlite").read_bytes(), b"SQLite format 3\x00not-a-valid-db")
            self.assertFalse((dst / "workspace/project.sqlite-wal").exists())
            ws_restored = sqlite3.connect(f"{(dst / 'workspace/project.sqlite').resolve().as_uri()}?mode=ro&immutable=1", uri=True)
            try:
                self.assertEqual(ws_restored.execute("SELECT name FROM items").fetchall(), [("ws-live-wal-item",)])
            finally:
                ws_restored.close()
            self.assertEqual((dst / "hermes/memories/daily.log").read_text(encoding="utf-8"), "user memory note\n")
            self.assertTrue((dst / "memories").is_symlink())
            self.assertEqual(os.readlink(dst / "memories"), "hermes/memories")
            self.assertFalse((dst / "access/devices.sqlite3-wal").exists())
            self.assertFalse((dst / "access/devices.sqlite3-shm").exists())

            # Live WAL row survived without needing -wal/-shm sidecars.
            self.assertFalse((dst / "context/context.sqlite-wal").exists())
            restored_con = sqlite3.connect(str(dst / "context/context.sqlite"))
            try:
                rows = restored_con.execute("SELECT body FROM notes").fetchall()
            finally:
                restored_con.close()
            self.assertEqual(rows, [("committed-wal-row",)])

            # Cross-username path relocation inside hermes/config.yaml.
            relocated = json.loads((dst / "hermes/config.yaml").read_text(encoding="utf-8"))
            self.assertEqual(relocated["terminal"]["cwd"], str(dst.resolve() / "workspace"))
            self.assertEqual(
                relocated["mcp_servers"]["momo_context"]["env"]["MOMO_CONTEXT_DIRECTORY"],
                str(dst.resolve() / "context"),
            )
            self.assertEqual(
                relocated["mcp_servers"]["momo_context"]["env"]["UNRELATED"],
                "/Applications/MoMo Agent.app",
            )

            # Strict permissions restored (including relay & bridge secrets).
            self.assertEqual(stat.S_IMODE(dst.stat().st_mode), 0o700)
            for priv in (
                "api-key",
                "connection.json",
                "hermes/.env",
                "tailscale/tailscaled.state",
                "connectors/config.json",
                "access/provider.json",
                "access/relay-room1.json",
                "superagent/state/momo-bridge.json",
            ):
                self.assertEqual(stat.S_IMODE((dst / priv).stat().st_mode), 0o600, priv)

            # Internal symlink preserved; lexically escaping & external symlinks and caches excluded.
            self.assertTrue((dst / "workspace/note-link.txt").is_symlink())
            self.assertEqual((dst / "workspace/note-link.txt").read_text(encoding="utf-8"), "hello")
            self.assertFalse((dst / "workspace/escape-link.txt").exists())
            self.assertFalse((dst / "workspace/lexical-escape.txt").exists())
            for excluded in (
                "agy/worktrees",
                "agy/bin/momo-cli",
                "superagent/state/momo-cli",
                "runtime/venv",
                "runtime/bytecode",
                "runtime/prepared.json",
                "runtime/prepared-before-1.0.json",
                "runtime/desktop-momo_agent.log",
                "runtime/desktop-momo_agent.pid",
                "runtime/agent.lock",
                "access/service.lock",
                "hermes/cache",
                "hermes/logs",
                "life-illustrations-cache",
                "tailscale/tailscaled.log1.txt",
                "access/phone-link.log.1",
                ".DS_Store",
            ):
                self.assertFalse((dst / excluded).exists(), f"Should be excluded: {excluded}")

            conn = momo_agent.read_connection(dst)
            self.assertEqual(conn["application"], "MoMoAgent")

    def test_exclude_audio_and_models_flags(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = _make_sample_agent_dir(root / "src")
            archive = root / "slim.momobackup"
            data_migration.export_backup(src, archive, include_audio=False, include_models=False)
            manifest = data_migration.inspect_backup(archive)
            self.assertFalse(manifest["include_audio"])
            self.assertFalse(manifest["include_models"])

            dst = root / "dst/Agent"
            data_migration.import_backup(dst, archive)
            self.assertFalse((dst / "context/audio").exists())
            self.assertFalse((dst / "models").exists())
            self.assertTrue((dst / "hermes/memories/MEMORY.md").is_file())

    def test_day_boundary_json_fallback(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = _make_sample_agent_dir(root / "src")
            (src / "runtime/transcript-reading.json").unlink()
            (src / "runtime/day-boundary.json").write_text('{"day_start_hour": 18}\n', encoding="utf-8")
            archive = root / "dayboundary.momobackup"
            data_migration.export_backup(src, archive, include_audio=False, include_models=False)
            self.assertEqual(data_migration.inspect_backup(archive)["day_start_hour"], 18)
            res = data_migration.import_backup(root / "dst/Agent", archive)
            self.assertEqual(res["day_start_hour"], 18)

            # Explicit transcript-reading.json (hour > 12) takes precedence over legacy day-boundary.json.
            (src / "runtime/transcript-reading.json").write_text('{"early_transcript_hour": 14}\n', encoding="utf-8")
            archive2 = root / "reading-precedence.momobackup"
            data_migration.export_backup(src, archive2, include_audio=False, include_models=False)
            self.assertEqual(data_migration.inspect_backup(archive2)["day_start_hour"], 14)

    def test_case_mismatched_workspace_wal_sidecar_is_sorted_and_skipped_via_inode(self) -> None:
        self.assertEqual(data_migration._sqlite_sidecar_base("workspace/Bar.sqlite-WAL"), "workspace/Bar.sqlite")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = _make_sample_agent_dir(root / "src")
            ws_dir = src / "workspace"
            lower_db = ws_dir / "bar.sqlite"
            con = sqlite3.connect(str(lower_db))
            con.executescript("PRAGMA journal_mode=WAL; CREATE TABLE t(v TEXT); INSERT INTO t VALUES('v1');")
            con.close()
            upper_db = ws_dir / "Bar.sqlite"
            if not (upper_db.exists() and os.path.samefile(lower_db, upper_db)):
                # Case-sensitive Linux filesystems do not alias Bar.sqlite to bar.sqlite; still verify sort order.
                (ws_dir / "Bar.sqlite-wal").write_bytes(b"placeholder")
                ordered = [rel for rel, _, _, _ in data_migration._collect_entries(src, include_audio=False, include_models=False)]
                self.assertLess(ordered.index("workspace/bar.sqlite"), ordered.index("workspace/Bar.sqlite-wal"))
                return

            # Case-insensitive APFS: opening via uppercase casing produces Bar.sqlite-wal alongside bar.sqlite.
            live = sqlite3.connect(str(upper_db))
            live.execute("PRAGMA wal_autocheckpoint=0")
            live.execute("INSERT INTO t VALUES('v2-upper-wal')")
            live.commit()
            try:
                archive = root / "case.momobackup"
                data_migration.export_backup(src, archive, include_audio=False, include_models=False)
            finally:
                live.close()

            dst = root / "dst/Agent"
            data_migration.import_backup(dst, archive)
            self.assertFalse((dst / "workspace/Bar.sqlite-wal").exists())
            self.assertFalse((dst / "workspace/bar.sqlite-wal").exists())
            chk = sqlite3.connect(f"{(dst / 'workspace/bar.sqlite').resolve().as_uri()}?mode=ro&immutable=1", uri=True)
            try:
                rows = chk.execute("SELECT v FROM t ORDER BY v").fetchall()
            finally:
                chk.close()
            self.assertEqual(rows, [("v1",), ("v2-upper-wal",)])

    def test_yaml_multi_section_summary_unquoted_relocation_readonly_and_no_double_prefix(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = _make_sample_agent_dir(root / "alice", config_as_yaml=True)
            # Mark config.yaml read-only (0o400) to verify relocation chmods before writing.
            os.chmod(src / "hermes/config.yaml", 0o400)
            archive = root / "yaml.momobackup"
            data_migration.export_backup(src, archive, include_audio=False, include_models=False)

            manifest = data_migration.inspect_backup(archive)
            self.assertEqual(manifest["model_provider"], "agy")
            self.assertEqual(manifest["model_name"], "gemini-4-neon-high")

            dst = root / "bob/Agent"
            res = data_migration.import_backup(dst, archive)
            self.assertEqual(res["rewritten_configs"], 1)
            self.assertEqual(res["model_provider"], "agy")
            self.assertEqual(res["model_name"], "gemini-4-neon-high")
            text = (dst / "hermes/config.yaml").read_text(encoding="utf-8")
            self.assertIn(f'cwd: "{dst.resolve()}/workspace"', text)
            self.assertIn(f"root: {dst.resolve()}\n", text)
            self.assertNotIn(str(src.resolve()), text)

            # Single-pass /private/var vs /var alias test: must never double-prefix to /private/private/var.
            probe_dir = root / "double_prefix"
            (probe_dir / "hermes").mkdir(parents=True)
            cfg = probe_dir / "hermes/config.yaml"
            cfg.write_text('terminal:\n  cwd: "/private/var/tmp/Agent/workspace"\n', encoding="utf-8")
            changed = data_migration._relocate_config_paths(
                probe_dir,
                ["/private/var/tmp/Agent", "/var/tmp/Agent"],
                "/private/var/tmp/Agent",
            )
            self.assertEqual(changed, 0)
            self.assertEqual(cfg.read_text(encoding="utf-8"), 'terminal:\n  cwd: "/private/var/tmp/Agent/workspace"\n')

    def test_atomic_swap_preserves_existing_on_corrupt_archive_and_rolls_back_on_replace_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = _make_sample_agent_dir(root / "src")
            archive = root / "good.momobackup"
            data_migration.export_backup(src, archive, include_audio=False, include_models=False)

            dst = _make_sample_agent_dir(root / "dst")
            marker = dst / "workspace/original-only.txt"
            marker.write_text("keep-me-safe", encoding="utf-8")

            # Corrupt a single byte inside a regular file payload while keeping tar structure valid.
            tampered = root / "tampered.momobackup"
            with tarfile.open(archive, mode="r") as rin, tarfile.open(tampered, mode="w") as wout:
                for member in rin.getmembers():
                    if member.isfile():
                        raw = rin.extractfile(member).read()
                        if member.name == "data/workspace/note.txt":
                            raw = b"HELLO"
                        info = tarfile.TarInfo(name=member.name)
                        info.size = len(raw)
                        info.mode = member.mode
                        wout.addfile(info, io.BytesIO(raw))
                    else:
                        wout.addfile(member)

            with self.assertRaisesRegex(data_migration.MigrationError, "完整性校验失败"):
                data_migration.import_backup(dst, tampered)
            self.assertEqual(marker.read_text(encoding="utf-8"), "keep-me-safe")
            self.assertEqual(list(dst.parent.glob(".Agent.importing.*")), [])

            # Simulate failure on second os.replace(staged, target): original target must roll back intact.
            real_replace = os.replace
            calls = {"count": 0}

            def _flaky_replace(src_p: os.PathLike[str] | str, dst_p: os.PathLike[str] | str) -> None:
                calls["count"] += 1
                if calls["count"] == 2:
                    raise OSError("Simulated swap failure")
                real_replace(src_p, dst_p)

            with mock.patch("data_migration.os.replace", side_effect=_flaky_replace):
                with self.assertRaisesRegex(OSError, "Simulated swap failure"):
                    data_migration.import_backup(dst, archive)
            self.assertEqual(marker.read_text(encoding="utf-8"), "keep-me-safe")
            self.assertEqual(list(dst.parent.glob(".Agent.importing.*")), [])

            # Positive control: valid archive replaces dst and creates rollback backup with marker.
            res = data_migration.import_backup(dst, archive)
            self.assertIsNotNone(res["backup_path"])
            backup = Path(res["backup_path"])
            self.assertEqual((backup / "workspace/original-only.txt").read_text(encoding="utf-8"), "keep-me-safe")
            self.assertFalse(marker.exists())

    def test_security_rejects_tar_slip_symlink_masquerade_bad_checksums_and_manifest_bounds(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            dst = root / "target/Agent"

            def _manifest_bytes(**overrides: object) -> bytes:
                payload = {
                    "schema_version": 1,
                    "format": data_migration.ARCHIVE_FORMAT,
                    "encrypted": False,
                    "exported_at": "2026-12-28T00:00:00+00:00",
                    "app_version": "1.0.0",
                    "source_data_dir": "/tmp/src",
                    "model_provider": "agy",
                    "model_name": "gemini-4-neon-high",
                    "include_audio": False,
                    "include_models": False,
                    "estimated_files": 1,
                    "estimated_bytes": 4,
                }
                payload.update(overrides)
                return json.dumps(payload).encode("utf-8")

            def _manifest_member(**overrides: object) -> tuple[tarfile.TarInfo, bytes]:
                return tarfile.TarInfo("manifest.json"), _manifest_bytes(**overrides)

            # 1. Path traversal.
            bad_traversal = root / "traversal.momobackup"
            _build_custom_tar(bad_traversal, [_manifest_member(), (tarfile.TarInfo("data/../escape.txt"), b"x")])
            with self.assertRaisesRegex(data_migration.MigrationError, "越界"):
                data_migration.import_backup(dst, bad_traversal)

            # 2. Escaping symlink.
            bad_sym = root / "bad-sym.momobackup"
            sym = tarfile.TarInfo("data/escape")
            sym.type = tarfile.SYMTYPE
            sym.linkname = "../../outside"
            _build_custom_tar(bad_sym, [_manifest_member(), (sym, None)])
            with self.assertRaisesRegex(data_migration.MigrationError, "越界符号链接"):
                data_migration.import_backup(dst, bad_sym)

            # 3. Writing through an internal symlink directory.
            bad_chain = root / "bad-chain.momobackup"
            sym_dir = tarfile.TarInfo("data/sub")
            sym_dir.type = tarfile.SYMTYPE
            sym_dir.linkname = "."
            _build_custom_tar(bad_chain, [_manifest_member(), (sym_dir, None), (tarfile.TarInfo("data/sub/file.txt"), b"x")])
            with self.assertRaisesRegex(data_migration.MigrationError, "符号链接目录"):
                data_migration.import_backup(dst, bad_chain)

            # 4. Symlink masquerading as kind="file" without size/sha256 MUST fail verification.
            bad_masq = root / "symlink-masq.momobackup"
            masq_sym = tarfile.TarInfo("data/workspace/evil_link")
            masq_sym.type = tarfile.SYMTYPE
            masq_sym.linkname = "../api-key"
            masq_cs = json.dumps({
                "schema_version": 1,
                "entries": {"data/workspace/evil_link": {"kind": "file"}},
            }).encode("utf-8")
            _build_custom_tar(bad_masq, [_manifest_member(), (masq_sym, None), (tarfile.TarInfo("checksums.json"), masq_cs)])
            with self.assertRaisesRegex(data_migration.MigrationError, "完整性校验失败"):
                data_migration.import_backup(dst, bad_masq)

            # 5. Non-dict entry in checksums.json raises MigrationError (not uncaught AttributeError).
            bad_cs = root / "bad-cs-entry.momobackup"
            cs_payload = json.dumps({"schema_version": 1, "entries": {"data/a.txt": "not-a-dict"}}).encode("utf-8")
            _build_custom_tar(bad_cs, [_manifest_member(), (tarfile.TarInfo("data/a.txt"), b"1"), (tarfile.TarInfo("checksums.json"), cs_payload)])
            with self.assertRaisesRegex(data_migration.MigrationError, "校验项格式非法"):
                data_migration.import_backup(dst, bad_cs)

            # 6. Hardlink, duplicate member, and truncated archive rejected.
            bad_lnk = root / "bad-lnk.momobackup"
            lnk = tarfile.TarInfo("data/hard")
            lnk.type = tarfile.LNKTYPE
            lnk.linkname = "data/api-key"
            _build_custom_tar(bad_lnk, [_manifest_member(), (lnk, None)])
            with self.assertRaisesRegex(data_migration.MigrationError, "不支持的文件类型"):
                data_migration.import_backup(dst, bad_lnk)

            bad_dup = root / "bad-dup.momobackup"
            _build_custom_tar(bad_dup, [_manifest_member(), (tarfile.TarInfo("data/a.txt"), b"1"), (tarfile.TarInfo("data/a.txt"), b"2")])
            with self.assertRaisesRegex(data_migration.MigrationError, "重复条目"):
                data_migration.import_backup(dst, bad_dup)

            truncated = root / "truncated.momobackup"
            _build_custom_tar(truncated, [_manifest_member(), (tarfile.TarInfo("data/a.txt"), b"1")])
            with self.assertRaisesRegex(data_migration.MigrationError, "checksums.json"):
                data_migration.import_backup(dst, truncated)

            # 7. Inspect rejects encrypted=True, unsupported schema_version, and negative estimated_bytes.
            enc_arc = root / "enc.momobackup"
            _build_custom_tar(enc_arc, [_manifest_member(encrypted=True)])
            with self.assertRaisesRegex(data_migration.MigrationError, "已加密"):
                data_migration.inspect_backup(enc_arc)

            ver_arc = root / "ver.momobackup"
            _build_custom_tar(ver_arc, [_manifest_member(schema_version=99)])
            with self.assertRaisesRegex(data_migration.MigrationError, "版本"):
                data_migration.inspect_backup(ver_arc)

            neg_arc = root / "neg.momobackup"
            _build_custom_tar(neg_arc, [_manifest_member(estimated_bytes=-100)])
            with self.assertRaisesRegex(data_migration.MigrationError, "体积字段非法"):
                data_migration.inspect_backup(neg_arc)

            # 8. Export destination inside data_dir & import archive inside data_dir rejected.
            src = _make_sample_agent_dir(root / "selfcheck")
            with self.assertRaisesRegex(data_migration.MigrationError, "不能放在 MoMo 数据目录内部"):
                data_migration.export_backup(src, src / "inside.momobackup")
            good = root / "ok.momobackup"
            data_migration.export_backup(src, good, include_audio=False, include_models=False)
            inside_archive = src / "moved-inside.momobackup"
            inside_archive.write_bytes(good.read_bytes())
            with self.assertRaisesRegex(data_migration.MigrationError, "位于目标数据目录内部"):
                data_migration.import_backup(src, inside_archive)

    def test_refuses_import_while_agent_or_service_lock_held_and_succeeds_after_release(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = _make_sample_agent_dir(root / "src")
            archive = root / "locktest.momobackup"
            data_migration.export_backup(src, archive, include_audio=False, include_models=False)

            dst = _make_sample_agent_dir(root / "dst")
            for rel_lock in ("runtime/agent.lock", "access/service.lock"):
                lock_file = dst / rel_lock
                holder = subprocess.Popen(
                    [
                        sys.executable,
                        "-c",
                        (
                            "import fcntl, sys; "
                            f"f = open({str(lock_file)!r}, 'r+b'); "
                            "fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB); "
                            "print('LOCKED', flush=True); "
                            "sys.stdin.readline()"
                        ),
                    ],
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    text=True,
                )
                try:
                    self.assertEqual(holder.stdout.readline().strip(), "LOCKED")
                    with self.assertRaisesRegex(data_migration.MigrationError, "仍在运行"):
                        data_migration.import_backup(dst, archive)
                finally:
                    if holder.stdin:
                        holder.stdin.write("release\n")
                        holder.stdin.flush()
                        holder.stdin.close()
                    if holder.stdout:
                        holder.stdout.close()
                    holder.wait(timeout=5)

            # Positive control: once locks are released, import succeeds cleanly.
            res = data_migration.import_backup(dst, archive)
            self.assertEqual(res["status"], "imported")

    def test_cli_end_to_end_export_inspect_import(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = _make_sample_agent_dir(root / "cli_src")
            archive = root / "cli.momobackup"
            dst = root / "cli_dst/Agent"
            cli = str(RUNTIME_DIR / "momo_agent.py")

            est = subprocess.run(
                [sys.executable, "-B", cli, "estimate-export", "--data-dir", str(src)],
                capture_output=True, text=True, check=True,
            )
            self.assertGreater(json.loads(est.stdout)["total_bytes"], 0)

            exp = subprocess.run(
                [sys.executable, "-B", cli, "export", "--data-dir", str(src), "--output", str(archive), "--exclude-models", "--progress"],
                capture_output=True, text=True, check=True,
            )
            exp_json = json.loads(exp.stdout)
            self.assertEqual(exp_json["status"], "exported")
            self.assertFalse(exp_json["include_models"])
            progress_lines = [line for line in exp.stderr.splitlines() if line.startswith("MOMO_MIGRATION ")]
            self.assertGreaterEqual(len(progress_lines), 2)
            self.assertEqual(json.loads(progress_lines[-1].removeprefix("MOMO_MIGRATION "))["phase"], "done")

            insp = subprocess.run(
                [sys.executable, "-B", cli, "inspect", "--input", str(archive)],
                capture_output=True, text=True, check=True,
            )
            self.assertEqual(json.loads(insp.stdout)["format"], data_migration.ARCHIVE_FORMAT)

            imp = subprocess.run(
                [sys.executable, "-B", cli, "import", "--data-dir", str(dst), "--input", str(archive), "--progress"],
                capture_output=True, text=True, check=True,
            )
            imp_json = json.loads(imp.stdout)
            self.assertEqual(imp_json["status"], "imported")
            self.assertTrue((dst / "context/audio/clip1.m4a").is_file())
            self.assertFalse((dst / "models").exists())

    def test_import_clears_machine_local_agy_session_meta_and_preserves_bridge_state(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = _make_sample_agent_dir(root / "mig_src")
            bridge_db = src / "superagent/bridge.sqlite"
            con = sqlite3.connect(str(bridge_db))
            try:
                con.execute("PRAGMA journal_mode=WAL")
                con.execute("CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT)")
                con.execute("CREATE TABLE chat_runs(run_id TEXT PRIMARY KEY, status TEXT)")
                con.executemany(
                    "INSERT INTO meta(key, value) VALUES(?, ?)",
                    [
                        ("agy_chat_session_id", "52a2df36-b186-4039-808c-ef925aa80961"),
                        ("agy_chat_turns", "16"),
                        ("agy_chat_prompt_hash", "298cb5f4f2317cb9"),
                        ("agy_chat_sessions_json", '{"work-1":"58875441-3305-4722-addb-869125bcdbc2"}'),
                        ("agy_proactive_session_id", "174f0fad-f046-4ebc-8543-573cb15a5604"),
                        ("agy_proactive_turns", "7"),
                        ("agy_proactive_prompt_hash", "62fff689302c02fe"),
                        # Portable state that MUST survive migration.
                        ("chat_mode", "creator"),
                        ("agy_chat_last_seen_seq", "2489"),
                        ("agy_trigger_cursor", "10792"),
                        ("external_trigger_cursor", "10792"),
                        ("agy_trigger_initialized", "1"),
                        ("proactive_baseline", "1"),
                    ],
                )
                con.execute("INSERT INTO chat_runs(run_id, status) VALUES('run_1', 'completed')")
                con.commit()
            finally:
                con.close()

            archive = root / "with-bridge.momobackup"
            data_migration.export_backup(src, archive)
            dst = root / "mig_dst/Agent"
            res = data_migration.import_backup(dst, archive)
            self.assertEqual(res["status"], "imported")

            # Imported bridge.sqlite clears all machine-local AGY session pointers without leaving WAL sidecars.
            dst_bridge = dst / "superagent/bridge.sqlite"
            self.assertTrue(dst_bridge.is_file())
            self.assertFalse((dst / "superagent/bridge.sqlite-wal").exists())
            self.assertFalse((dst / "superagent/bridge.sqlite-shm").exists())

            dst_con = sqlite3.connect(f"{dst_bridge.resolve().as_uri()}?mode=ro&immutable=1", uri=True)
            try:
                meta_map = dict(dst_con.execute("SELECT key, value FROM meta").fetchall())
                runs = dst_con.execute("SELECT run_id, status FROM chat_runs").fetchall()
            finally:
                dst_con.close()

            for key in data_migration.EPHEMERAL_BRIDGE_META_KEYS:
                self.assertNotIn(key, meta_map, f"Machine-local key must be cleared on import: {key}")
            self.assertEqual(meta_map["chat_mode"], "creator")
            self.assertEqual(meta_map["agy_chat_last_seen_seq"], "2489")
            self.assertEqual(meta_map["agy_trigger_cursor"], "10792")
            self.assertEqual(meta_map["external_trigger_cursor"], "10792")
            self.assertEqual(meta_map["agy_trigger_initialized"], "1")
            self.assertEqual(meta_map["proactive_baseline"], "1")
            self.assertEqual(runs, [("run_1", "completed")])

            # Source bridge.sqlite was not mutated by export/import.
            src_con = sqlite3.connect(str(bridge_db))
            try:
                src_sid = src_con.execute("SELECT value FROM meta WHERE key='agy_chat_session_id'").fetchone()
            finally:
                src_con.close()
            self.assertEqual(src_sid, ("52a2df36-b186-4039-808c-ef925aa80961",))

            # Edge cases: absent, 0-byte, table-less, and read-only (0o400) bridge.sqlite.
            empty_stage = root / "edge_stage"
            (empty_stage / "superagent").mkdir(parents=True)
            edge_db = empty_stage / "superagent/bridge.sqlite"
            self.assertEqual(data_migration._clear_machine_local_bridge_sessions(empty_stage), 0)
            edge_db.write_bytes(b"")
            self.assertEqual(data_migration._clear_machine_local_bridge_sessions(empty_stage), 0)
            no_meta_con = sqlite3.connect(str(edge_db))
            try:
                no_meta_con.execute("CREATE TABLE other(id INT)")
                no_meta_con.commit()
            finally:
                no_meta_con.close()
            self.assertEqual(data_migration._clear_machine_local_bridge_sessions(empty_stage), 0)

            ro_con = sqlite3.connect(str(edge_db))
            try:
                ro_con.execute("CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT)")
                ro_con.execute("INSERT INTO meta VALUES('agy_chat_session_id', 'ro-stale')")
                ro_con.commit()
            finally:
                ro_con.close()
            os.chmod(edge_db, 0o400)
            self.assertEqual(data_migration._clear_machine_local_bridge_sessions(empty_stage), 1)
            self.assertEqual(stat.S_IMODE(edge_db.stat().st_mode), 0o600)


if __name__ == "__main__":
    unittest.main()

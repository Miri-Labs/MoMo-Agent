"""Unit & integration tests for Space auto-ingestion, star curation, manual notes, and Profile preferences."""
from __future__ import annotations

import asyncio
import json
import os
import sqlite3
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from aiohttp.test_utils import TestClient, TestServer

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Apps/MacApp/Runtime"))
sys.path.insert(0, str(ROOT / "Apps/MacApp/Access"))
sys.path.insert(0, str(ROOT / "Apps/MacApp/Context"))

import access_server
import conversation_store
import momo_agent
import rtc_transport
import space_store
from superagent_gateway import SuperAgentGateway


def _make_store(tmp: Path) -> conversation_store.ProductStore:
    conn = {"assistant_id": "11111111-1111-1111-1111-111111111111", "workspace_id": "22222222-2222-2222-2222-222222222222"}
    return conversation_store.ProductStore(tmp / "conversation.sqlite", conn, asset_directory=tmp / "assets")


class SpaceStoreUnitTests(unittest.TestCase):
    def test_bidirectional_auto_ingestion_strips_extensions_and_skips_recordings(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            store = _make_store(tmp)
            assets = tmp / "assets"
            assets.mkdir(exist_ok=True)

            html_bytes = "<!doctype html><html><head><title>首尔行程</title><meta name='description' content='不折返路线'></head><body><h1>布丁狗咖啡</h1><h2>圣水洞</h2></body></html>".encode("utf-8")
            html_sha = conversation_store._store_deliverable_asset(assets, html_bytes)
            md_bytes = '# 欧莱雅 POC\n\n四套大纲更简洁。\n```momo-choices\n{"kind":"decision","title":"测试"}\n```\n'.encode("utf-8")
            md_sha = conversation_store._store_deliverable_asset(assets, md_bytes)

            with store.db:
                store.db.execute(
                    "INSERT INTO messages(id, role, content, created_at, attachments_json) VALUES(?,?,?,?,?)",
                    (
                        "user-msg-1",
                        "user",
                        "发给你一张参考图和录像",
                        1000.0,
                        json.dumps([
                            {"id": "AAAAAAAA-1111-1111-1111-111111111111", "name": "参考图.png", "kind": "image", "media_type": "image/png", "byte_count": 1024, "asset_sha256": "a" * 64},
                            {"id": "BBBBBBBB-2222-2222-2222-222222222222", "name": "攀岩录像.mp4", "kind": "document", "media_type": "video/mp4", "byte_count": 2048, "asset_sha256": "b" * 64, "duration_seconds": 24.0},
                            {"id": "CCCCCCCC-3333-3333-3333-333333333333", "name": "录音引用", "kind": "document", "media_type": "application/json", "byte_count": 0, "recording": {"library_id": "11111111-1111-1111-1111-111111111111", "sessions": []}},
                        ]),
                    ),
                )
                store.db.execute(
                    "INSERT INTO messages(id, role, content, created_at, attachments_json) VALUES(?,?,?,?,?)",
                    (
                        "asst-msg-1",
                        "assistant",
                        "整理好了",
                        1010.0,
                        json.dumps([
                            {"id": "DDDDDDDD-4444-4444-4444-444444444444", "name": "首尔周六行程卡.html", "kind": "document", "media_type": "text/html", "byte_count": len(html_bytes), "asset_sha256": html_sha},
                            {"id": "EEEEEEEE-5555-5555-5555-555555555555", "name": "欧莱雅方案对比.md", "kind": "document", "media_type": "text/markdown", "byte_count": len(md_bytes), "asset_sha256": md_sha},
                        ]),
                    ),
                )

            res = space_store.list_space_items(store.db, asset_directory=assets)
            items = {it["id"]: it for it in res["items"]}

            # Recording reference must NOT appear in Space.
            self.assertNotIn("att:cccccccc-3333-3333-3333-333333333333", items)
            self.assertEqual(len(items), 4)

            img_item = items["att:aaaaaaaa-1111-1111-1111-111111111111"]
            self.assertEqual(img_item["item_type"], "image")
            self.assertEqual(img_item["source"], "user")
            self.assertEqual(img_item["title"], "参考图")
            self.assertFalse(img_item["title"].endswith(".png"))

            vid_item = items["att:bbbbbbbb-2222-2222-2222-222222222222"]
            self.assertEqual(vid_item["item_type"], "video")
            self.assertEqual(vid_item["title"], "攀岩录像")
            self.assertEqual(vid_item["attachment"]["duration_seconds"], 24.0)

            html_item = items["att:dddddddd-4444-4444-4444-444444444444"]
            self.assertEqual(html_item["item_type"], "html")
            self.assertEqual(html_item["badge"], "交互页")
            self.assertEqual(html_item["source"], "momo")
            self.assertEqual(html_item["title"], "首尔周六行程卡")
            self.assertEqual(html_item["excerpt"], "不折返路线")
            self.assertEqual(html_item["preview_lines"], ["布丁狗咖啡", "圣水洞"])

            md_item = items["att:eeeeeeee-5555-5555-5555-555555555555"]
            self.assertEqual(md_item["item_type"], "doc")
            self.assertEqual(md_item["badge"], "文档")
            self.assertEqual(md_item["title"], "欧莱雅方案对比")
            self.assertIn("四套大纲更简洁", md_item["excerpt"])
            self.assertNotIn("momo-choices", md_item["excerpt"])

            # Verify partial index is used (zero full-table scan).
            plan = [
                " ".join(str(x) for x in r)
                for r in store.db.execute(
                    "EXPLAIN QUERY PLAN SELECT seq, id, role, content, attachments_json, created_at "
                    "FROM messages "
                    "WHERE attachments_json IS NOT NULL AND attachments_json != '' AND attachments_json != '[]' "
                    "ORDER BY seq DESC LIMIT 50"
                ).fetchall()
            ]
            self.assertTrue(any("messages_with_attachments" in line for line in plan), f"Expected partial index in plan: {plan}")
            store.db.close()

    def test_star_toggle_asset_vs_chat_snippet_and_manual_notes(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            store = _make_store(tmp)
            with store.db:
                store.db.execute(
                    "INSERT INTO messages(id, role, content, created_at, attachments_json) VALUES(?,?,?,?,?)",
                    (
                        "user-text-1",
                        "user",
                        "婚礼场地锁定瑞金洲际馨源楼和和平官邸二选一，预算 7.5-9.5 万。",
                        2000.0,
                        None,
                    ),
                )
                store.db.execute(
                    "INSERT INTO messages(id, role, content, created_at, attachments_json) VALUES(?,?,?,?,?)",
                    (
                        "asst-att-1",
                        "assistant",
                        "给你看图",
                        2001.0,
                        json.dumps([{"id": "12345678-1234-1234-1234-1234567890ab", "name": "demo.png", "kind": "image", "media_type": "image/png", "byte_count": 100, "asset_sha256": "c" * 64}]),
                    ),
                )

            att_id = "att:12345678-1234-1234-1234-1234567890ab"
            msg_id = "msg:user-text-1"

            # Star asset -> stays in Space when unstarred.
            r1 = space_store.set_space_star(store.db, item_id=att_id, starred=True)
            self.assertTrue(r1["starred"])
            self.assertIn(att_id, r1["starred_ids"])
            r2 = space_store.set_space_star(store.db, item_id=att_id, starred=False)
            self.assertFalse(r2["starred"])
            listed = space_store.list_space_items(store.db)
            self.assertTrue(any(it["id"] == att_id and not it["starred"] for it in listed["items"]))

            # Star plain text message -> enters Space as starred snippet; unstar removes it cleanly.
            r3 = space_store.set_space_star(store.db, item_id=msg_id, starred=True, message_id="user-text-1")
            self.assertTrue(r3["starred"])
            listed2 = space_store.list_space_items(store.db)
            snippet = next((it for it in listed2["items"] if it["id"] == msg_id), None)
            self.assertIsNotNone(snippet)
            self.assertTrue(snippet["is_chat_snippet"])
            self.assertTrue(snippet["starred"])
            self.assertEqual(snippet["badge"], "聊天摘录")

            space_store.set_space_star(store.db, item_id=msg_id, starred=False)
            listed3 = space_store.list_space_items(store.db)
            self.assertFalse(any(it["id"] == msg_id for it in listed3["items"]))

            # Manual note create & delete.
            created = space_store.create_space_note(store.db, kind="doc", title="看场清单", content="- 确认草坪费用\n- 确认投影仪")
            note_id = created["item"]["id"]
            self.assertTrue(note_id.startswith("note:"))
            self.assertEqual(created["item"]["badge"], "文档")
            with self.assertRaises(ValueError):
                space_store.delete_space_note(store.db, item_id=att_id)
            deleted = space_store.delete_space_note(store.db, item_id=note_id)
            self.assertTrue(deleted["deleted"])
            store.db.close()

    def test_profile_preferences_read_write_and_security_guards(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            store = _make_store(tmp)
            # Default fallback when file does not exist
            initial = space_store.read_profile_preferences(tmp, store.db)
            self.assertTrue(initial["is_default"])
            self.assertEqual(initial["path"], "PROACTIVE_PREFERENCES.md")
            self.assertGreaterEqual(initial["companion_days"], 1)

            # Write valid markdown
            written = space_store.write_profile_preferences(tmp, "# 我的偏好\n\n- 简洁直给\n", store.db)
            self.assertFalse(written["is_default"])
            target = tmp / "memories" / "PROACTIVE_PREFERENCES.md"
            self.assertTrue(target.is_file())
            self.assertEqual(target.stat().st_mode & 0o777, 0o600)
            self.assertGreaterEqual(written["memory_count"], 1)

            # Reject NUL bytes, empty content, oversized content
            with self.assertRaises(ValueError):
                space_store.write_profile_preferences(tmp, "bad\x00text", store.db)
            with self.assertRaises(ValueError):
                space_store.write_profile_preferences(tmp, "   \n  ", store.db)
            with self.assertRaises(ValueError):
                space_store.write_profile_preferences(tmp, "x" * (space_store.MAX_PREFERENCES_BYTES + 1), store.db)

            # Reject symlink attack
            target.unlink()
            outside = tmp / "outside.txt"
            outside.write_text("secret", encoding="utf-8")
            target.symlink_to(outside)
            with self.assertRaises(ValueError):
                space_store.read_profile_preferences(tmp, store.db)
            with self.assertRaises(ValueError):
                space_store.write_profile_preferences(tmp, "# overwrite", store.db)
            self.assertEqual(outside.read_text(encoding="utf-8"), "secret")
            store.db.close()

    def test_route_allowlist_and_access_server_parity(self):
        # Positive route checks
        self.assertIsNotNone(rtc_transport.permitted_route("GET", "/momo/v1/profile/preferences"))
        self.assertIsNotNone(rtc_transport.permitted_route("POST", "/momo/v1/profile/preferences"))
        self.assertIsNotNone(rtc_transport.permitted_route("GET", "/momo/v1/space"))
        self.assertIsNotNone(rtc_transport.permitted_route("GET", "/momo/v1/space?limit=200"))
        self.assertIsNotNone(rtc_transport.permitted_route("POST", "/momo/v1/space/star"))
        self.assertIsNotNone(rtc_transport.permitted_route("POST", "/momo/v1/space/notes"))
        self.assertIsNotNone(rtc_transport.permitted_route("POST", "/momo/v1/space/notes/delete"))

        # Negative bounds checks
        self.assertIsNone(rtc_transport.permitted_route("GET", "/momo/v1/space?limit=9999"))
        self.assertIsNone(rtc_transport.permitted_route("DELETE", "/momo/v1/space/notes"))
        self.assertIsNone(rtc_transport.permitted_route("GET", "/momo/v1/profile/preferences?foo=bar"))

        # Access server observability & compression parity
        for path in ("/momo/v1/profile/preferences", "/momo/v1/space", "/momo/v1/space/star", "/momo/v1/space/notes", "/momo/v1/space/notes/delete"):
            self.assertIn(path, access_server.routes)
        self.assertIn("/momo/v1/space", access_server._COMPRESSIBLE_PATHS)
        self.assertIn("/momo/v1/profile/preferences", access_server._COMPRESSIBLE_PATHS)

    def test_canonical_ids_nonexistent_note_star_and_asset_lru_cache(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            store = _make_store(tmp)
            assets = tmp / "assets"
            assets.mkdir(exist_ok=True)
            user_uuid = "11111111-2222-3333-4444-555555555555"
            att_uuid = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
            html_bytes = b"<html><head><title>LRU Test</title><meta name='description' content='Cached desc'></head><body><h1>Head</h1></body></html>"
            html_sha = conversation_store._store_deliverable_asset(assets, html_bytes)

            with store.db:
                store.db.execute(
                    "INSERT INTO messages(id, role, content, created_at, attachments_json) VALUES(?,?,?,?,?)",
                    (f"user-{user_uuid}", "user", "Canonical user text", 3000.0, None),
                )
                # Insert 3 recording-only messages newer than the real attachment to verify pagination past them.
                store.db.execute(
                    "INSERT INTO messages(id, role, content, created_at, attachments_json) VALUES(?,?,?,?,?)",
                    (
                        "asst-real-1",
                        "assistant",
                        "Real attachment",
                        3001.0,
                        json.dumps([{"id": att_uuid, "name": "demo.html", "kind": "document", "media_type": "text/html", "byte_count": len(html_bytes), "asset_sha256": html_sha}]),
                    ),
                )
                for i in range(3):
                    store.db.execute(
                        "INSERT INTO messages(id, role, content, created_at, attachments_json) VALUES(?,?,?,?,?)",
                        (
                            f"rec-only-{i}",
                            "user",
                            "Recording ref",
                            3002.0 + i,
                            json.dumps([{"id": f"rec-{i}", "name": "录音", "kind": "document", "media_type": "application/json", "byte_count": 0, "recording": {"library_id": "lib", "sessions": []}}]),
                        ),
                    )

            # Star with raw `<UUID>:user` suffix -> must normalize to `msg:user-<uuid>` and find DB message.
            star_msg = space_store.set_space_star(store.db, item_id=f"msg:{user_uuid.upper()}:user", starred=True)
            self.assertEqual(star_msg["item_id"], f"msg:user-{user_uuid}")
            self.assertIn(f"msg:user-{user_uuid}", star_msg["starred_ids"])

            # Star with uppercase `att:<UUID>` -> must normalize to lowercase matching `list_space_items`.
            star_att = space_store.set_space_star(store.db, item_id=f"att:{att_uuid}", starred=True)
            self.assertEqual(star_att["item_id"], f"att:{att_uuid.lower()}")

            # Starring a nonexistent manual note must fail with LookupError (no orphan star rows).
            with self.assertRaises(LookupError):
                space_store.set_space_star(store.db, item_id="note:doesnotexist", starred=True)

            # Even with limit=2 (smaller than 3 recording-only messages), pagination finds the real attachment.
            space_store._ASSET_META_CACHE.clear()
            with patch("space_store._read_bounded_asset_text", wraps=space_store._read_bounded_asset_text) as spy_read:
                res1 = space_store.list_space_items(store.db, asset_directory=assets, limit=2)
                self.assertEqual(spy_read.call_count, 1)
                found_att = next((it for it in res1["items"] if it["id"] == f"att:{att_uuid.lower()}"), None)
                self.assertIsNotNone(found_att)
                self.assertTrue(found_att["starred"])
                self.assertEqual(found_att["excerpt"], "Cached desc")

                # Second call must hit content-addressed LRU cache with ZERO extra disk reads.
                res2 = space_store.list_space_items(store.db, asset_directory=assets, limit=2)
                self.assertEqual(spy_read.call_count, 1)
                self.assertEqual(len(res2["items"]), len(res1["items"]))

            store.db.close()

    def test_binary_attachments_skip_disk_excerpt_extraction(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            store = _make_store(tmp)
            assets = tmp / "assets"
            assets.mkdir(exist_ok=True)

            pdf_sha = conversation_store._store_deliverable_asset(
                assets, b"%PDF-1.7\n1 0 obj\n<< /Type /Catalog >>\nendobj\n"
            )
            docx_sha = conversation_store._store_deliverable_asset(
                assets, b"PK\x03\x04\x14\x00\x00\x00[Content_Types].xml\x00binary"
            )
            zip_sha = conversation_store._store_deliverable_asset(
                assets, b"PK\x03\x04\x14\x00\x00\x00archive/file.bin\x00\xff"
            )
            xlsx_sha = conversation_store._store_deliverable_asset(
                assets, b"PK\x03\x04\x14\x00xl/workbook.xml\x00\x01"
            )
            bin_sha = conversation_store._store_deliverable_asset(
                assets, b"\x7fELF\x02\x01\x01\x00binary-blob"
            )
            txt_sha = conversation_store._store_deliverable_asset(
                assets, "纯文本备忘录：明天上午十点确认场地。".encode("utf-8")
            )
            json_sha = conversation_store._store_deliverable_asset(
                assets, '{"goal":"clean_excerpt"}'.encode("utf-8")
            )
            readme_sha = conversation_store._store_deliverable_asset(
                assets, "Extensionless plain text README".encode("utf-8")
            )
            nul_txt_sha = conversation_store._store_deliverable_asset(
                assets, b"mislabelled\x00binary-inside-txt"
            )

            with store.db:
                store.db.execute(
                    "INSERT INTO messages(id, role, content, created_at, attachments_json) VALUES(?,?,?,?,?)",
                    (
                        "msg-binary-1",
                        "user",
                        "附上合同和压缩包",
                        4000.0,
                        json.dumps([
                            {"id": "10000000-0000-0000-0000-000000000001", "name": "合同.pdf", "kind": "document", "media_type": "application/pdf", "byte_count": 48, "asset_sha256": pdf_sha},
                            {"id": "10000000-0000-0000-0000-000000000002", "name": "伪装文本.pdf", "kind": "document", "media_type": "text/plain", "byte_count": 48, "asset_sha256": pdf_sha},
                            {"id": "10000000-0000-0000-0000-000000000003", "name": "方案.docx", "kind": "document", "media_type": "application/vnd.openxmlformats-officedocument.wordprocessingml.document", "byte_count": 48, "asset_sha256": docx_sha},
                            {"id": "10000000-0000-0000-0000-000000000004", "name": "归档.zip", "kind": "document", "media_type": "application/zip", "byte_count": 48, "asset_sha256": zip_sha},
                            {"id": "10000000-0000-0000-0000-000000000005", "name": "预算表.xlsx", "kind": "document", "media_type": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", "byte_count": 48, "asset_sha256": xlsx_sha},
                            {"id": "10000000-0000-0000-0000-000000000006", "name": "payload.bin", "kind": "document", "media_type": "application/octet-stream", "byte_count": 32, "asset_sha256": bin_sha},
                            {"id": "10000000-0000-0000-0000-000000000007", "name": "备忘.txt", "kind": "document", "media_type": "text/plain", "byte_count": 64, "asset_sha256": txt_sha},
                            {"id": "10000000-0000-0000-0000-000000000008", "name": "配置.json", "kind": "document", "media_type": "application/json", "byte_count": 32, "asset_sha256": json_sha},
                            {"id": "10000000-0000-0000-0000-000000000009", "name": "README", "kind": "document", "media_type": "text/plain; charset=utf-8", "byte_count": 32, "asset_sha256": readme_sha},
                            {"id": "10000000-0000-0000-0000-00000000000a", "name": "坏文本.txt", "kind": "document", "media_type": "text/plain", "byte_count": 32, "asset_sha256": nul_txt_sha},
                        ]),
                    ),
                )

            space_store._ASSET_META_CACHE.clear()
            read_shas: list[str] = []
            orig_read = space_store._read_bounded_asset_text

            def _spy_read(asset_directory, sha256, max_bytes=24_576):
                read_shas.append(sha256)
                return orig_read(asset_directory, sha256, max_bytes=max_bytes)

            with patch("space_store._read_bounded_asset_text", side_effect=_spy_read):
                res = space_store.list_space_items(store.db, asset_directory=assets)

            items = {it["id"]: it for it in res["items"]}
            # Binary files must NEVER even be read from disk for excerpt extraction.
            self.assertNotIn(pdf_sha, read_shas)
            self.assertNotIn(docx_sha, read_shas)
            self.assertNotIn(zip_sha, read_shas)
            self.assertNotIn(xlsx_sha, read_shas)
            self.assertNotIn(bin_sha, read_shas)
            self.assertEqual(set(read_shas), {txt_sha, json_sha, readme_sha, nul_txt_sha})

            for suffix in ("01", "02", "03", "04", "05", "06", "0a"):
                item = items[f"att:10000000-0000-0000-0000-0000000000{suffix}"]
                self.assertEqual(item["excerpt"], "附上合同和压缩包")
                self.assertNotIn("%PDF", item["excerpt"])
                self.assertNotIn("PK", item["excerpt"])
                self.assertNotIn("Content_Types", item["excerpt"])

            self.assertIn("纯文本备忘录", items["att:10000000-0000-0000-0000-000000000007"]["excerpt"])
            self.assertIn("clean_excerpt", items["att:10000000-0000-0000-0000-000000000008"]["excerpt"])
            self.assertIn("Extensionless plain text README", items["att:10000000-0000-0000-0000-000000000009"]["excerpt"])
            store.db.close()

    def test_preferences_symlink_checked_before_mkdir_and_lock(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            outside_dir = tmp / "outside_dir"
            outside_dir.mkdir()
            data_dir = tmp / "agent_data"
            data_dir.mkdir()
            (data_dir / "memories").symlink_to(outside_dir)

            # 1) memories symlink -> must fail BEFORE touching outside_dir or creating .notebooks.lock
            with self.assertRaises(ValueError):
                space_store.read_profile_preferences(data_dir)
            with self.assertRaises(ValueError):
                space_store.write_profile_preferences(data_dir, "# attack")
            self.assertEqual(list(outside_dir.iterdir()), [])

            # 2) broken memories symlink -> must fail before mkdir
            (data_dir / "memories").unlink()
            missing_target = tmp / "nonexistent_target"
            (data_dir / "memories").symlink_to(missing_target)
            with self.assertRaises(ValueError):
                space_store.write_profile_preferences(data_dir, "# attack")
            self.assertFalse(missing_target.exists())

            # 3) real memories dir + .notebooks.lock symlink -> O_NOFOLLOW rejects without modifying target
            (data_dir / "memories").unlink()
            (data_dir / "memories").mkdir()
            outside_file = tmp / "victim.txt"
            outside_file.write_text("keep-me", encoding="utf-8")
            os.chmod(outside_file, 0o644)
            (data_dir / "memories" / ".notebooks.lock").symlink_to(outside_file)
            with self.assertRaises(ValueError):
                space_store.read_profile_preferences(data_dir)
            with self.assertRaises(ValueError):
                space_store.write_profile_preferences(data_dir, "# attack")
            self.assertEqual(outside_file.read_text(encoding="utf-8"), "keep-me")
            self.assertEqual(outside_file.stat().st_mode & 0o777, 0o644)

            # 4) real memories dir + PROACTIVE_PREFERENCES.md symlink -> rejected BEFORE creating .notebooks.lock
            (data_dir / "memories" / ".notebooks.lock").unlink()
            (data_dir / "memories" / "PROACTIVE_PREFERENCES.md").symlink_to(outside_file)
            with self.assertRaises(ValueError):
                space_store.read_profile_preferences(data_dir)
            with self.assertRaises(ValueError):
                space_store.write_profile_preferences(data_dir, "# attack")
            self.assertFalse((data_dir / "memories" / ".notebooks.lock").exists())
            self.assertEqual(outside_file.read_text(encoding="utf-8"), "keep-me")

            # 5) legitimate internal MoMoMemory layout: <data>/memories -> hermes/memories works cleanly
            (data_dir / "memories" / "PROACTIVE_PREFERENCES.md").unlink()
            (data_dir / "memories").rmdir()
            hermes_mem = data_dir / "hermes" / "memories"
            hermes_mem.mkdir(parents=True)
            (data_dir / "memories").symlink_to("hermes/memories")
            written_internal = space_store.write_profile_preferences(data_dir, "# 内部软链布局\n- 正常读写\n")
            self.assertFalse(written_internal["is_default"])
            self.assertGreaterEqual(written_internal["memory_count"], 1)
            read_internal = space_store.read_profile_preferences(data_dir)
            self.assertIn("内部软链布局", read_internal["content"])

    def test_set_space_star_and_delete_parameter_validation(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            store = _make_store(tmp)
            # Mismatched message_id vs item_id
            with self.assertRaises(ValueError):
                space_store.set_space_star(store.db, item_id="msg:abc", starred=True, message_id="xyz", content="hi")
            # Control character / oversized message_id
            with self.assertRaises(ValueError):
                space_store.set_space_star(store.db, item_id="msg:abc", starred=True, message_id="abc\x07", content="hi")
            with self.assertRaises(ValueError):
                space_store.set_space_star(store.db, item_id="msg:abc", starred=True, message_id="a" * 300, content="hi")
            # NUL in title or content
            with self.assertRaises(ValueError):
                space_store.set_space_star(store.db, item_id="msg:abc", starred=True, title="t\x00x", content="hi")
            with self.assertRaises(ValueError):
                space_store.set_space_star(store.db, item_id="msg:abc", starred=True, content="body\x00bad")
            # Invalid source
            with self.assertRaises(ValueError):
                space_store.set_space_star(store.db, item_id="msg:abc", starred=True, content="hi", source="robot")
            # delete_space_note rejects control chars
            with self.assertRaises(ValueError):
                space_store.delete_space_note(store.db, item_id="note:bad\nid")
            # Canonical equivalent item_id & message_id succeeds
            user_uuid = "11111111-2222-3333-4444-555555555555"
            res = space_store.set_space_star(
                store.db,
                item_id=f"msg:user-{user_uuid}",
                starred=True,
                message_id=f"{user_uuid.upper()}:user",
                content="Canonical match works",
            )
            self.assertEqual(res["item_id"], f"msg:user-{user_uuid}")
            store.db.close()


class SpaceAndProfileGatewayHTTPTests(unittest.IsolatedAsyncioTestCase):
    async def test_gateway_routes_and_sse_resource_changed_events(self):
        with tempfile.TemporaryDirectory() as td:
            data = Path(td) / "Agent"
            conn = momo_agent.initialize(data, 19839)
            gateway = SuperAgentGateway(
                data,
                conn,
                python_executable=Path(sys.executable),
                base_env={},
                manage_dsh=False,
            )
            self.addCleanup(gateway.bridge.close)
            self.addCleanup(gateway.store.db.close)

            ephemeral_events: list[tuple[str, dict]] = []
            orig_publish = gateway.store.events.publish_ephemeral

            def _capture(kind, payload):
                ephemeral_events.append((kind, dict(payload)))
                return orig_publish(kind, payload)

            gateway.store.events.publish_ephemeral = _capture

            async with TestClient(TestServer(gateway.create_app())) as client:
                auth = {"Authorization": f"Bearer {gateway.api_key}"}

                # Unauthorized rejected
                self.assertEqual((await client.get("/momo/v1/profile/preferences")).status, 401)
                self.assertEqual((await client.get("/momo/v1/space")).status, 401)

                # GET default preferences -> POST update -> GET persisted + SSE memories event
                r_get = await client.get("/momo/v1/profile/preferences", headers=auth)
                self.assertEqual(r_get.status, 200)
                pref_initial = await r_get.json()
                self.assertTrue(pref_initial["is_default"])

                r_save = await client.post(
                    "/momo/v1/profile/preferences",
                    headers=auth,
                    json={"content": "# 偏好\n- 直给结论\n"},
                )
                self.assertEqual(r_save.status, 200)
                pref_saved = await r_save.json()
                self.assertFalse(pref_saved["is_default"])
                self.assertIn(("resource.changed", {"resource": "memories"}), ephemeral_events)

                # Invalid payload rejected with 400
                r_bad_pref = await client.post(
                    "/momo/v1/profile/preferences",
                    headers=auth,
                    json={"content": "   ", "extra": 1},
                )
                self.assertEqual(r_bad_pref.status, 400)

                # Create note -> emits SSE space event with etag & origin_op_id -> appears in GET /momo/v1/space
                ephemeral_events.clear()
                op_note = "11111111-aaaa-bbbb-cccc-000000000001"
                r_note = await client.post(
                    "/momo/v1/space/notes",
                    headers={**auth, "Idempotency-Key": op_note},
                    json={"kind": "note", "title": "现场记录", "content": "灯光偏暖"},
                )
                self.assertEqual(r_note.status, 200)
                note_payload = await r_note.json()
                note_id = note_payload["item"]["id"]
                self.assertTrue(note_payload.get("etag"))
                self.assertEqual(note_payload.get("origin_op_id"), op_note)
                self.assertTrue(
                    any(
                        kind == "resource.changed"
                        and ev.get("resource") == "space"
                        and ev.get("origin_op_id") == op_note
                        and ev.get("etag") == note_payload["etag"]
                        for kind, ev in ephemeral_events
                    )
                )

                r_space = await client.get("/momo/v1/space?limit=50", headers=auth)
                self.assertEqual(r_space.status, 200)
                etag = r_space.headers.get("ETag")
                self.assertTrue(etag)
                space_data = await r_space.json()
                self.assertTrue(any(it["id"] == note_id for it in space_data["items"]))

                # Conditional GET with matching If-None-Match -> 304 Not Modified
                r_304 = await client.get("/momo/v1/space?limit=50", headers={**auth, "If-None-Match": etag})
                self.assertEqual(r_304.status, 304)
                self.assertEqual(r_304.headers.get("ETag"), etag)

                # Invalid query rejected with 400
                self.assertEqual((await client.get("/momo/v1/space?limit=9999", headers=auth)).status, 400)
                self.assertEqual((await client.get("/momo/v1/space?foo=bar", headers=auth)).status, 400)
                self.assertEqual((await client.get("/momo/v1/space?cursor=bad!cursor", headers=auth)).status, 400)

                # Star existing note -> 200; star nonexistent note -> 404
                ephemeral_events.clear()
                op_star = "11111111-aaaa-bbbb-cccc-000000000002"
                r_star = await client.post(
                    "/momo/v1/space/star",
                    headers={**auth, "Idempotency-Key": op_star},
                    json={"item_id": note_id, "starred": True},
                )
                self.assertEqual(r_star.status, 200)
                star_payload = await r_star.json()
                self.assertTrue(star_payload["starred"])
                self.assertTrue(star_payload.get("etag"))
                self.assertNotEqual(star_payload["etag"], etag)
                self.assertTrue(
                    any(
                        kind == "resource.changed"
                        and ev.get("resource") == "space"
                        and ev.get("origin_op_id") == op_star
                        for kind, ev in ephemeral_events
                    )
                )

                r_missing = await client.post(
                    "/momo/v1/space/star",
                    headers=auth,
                    json={"item_id": "note:missing123", "starred": True},
                )
                self.assertEqual(r_missing.status, 404)

                # Delete manual note -> 200 + SSE space event
                ephemeral_events.clear()
                r_del = await client.post(
                    "/momo/v1/space/notes/delete",
                    headers=auth,
                    json={"item_id": note_id},
                )
                self.assertEqual(r_del.status, 200)
                self.assertTrue((await r_del.json())["deleted"])
                self.assertTrue(
                    any(kind == "resource.changed" and ev.get("resource") == "space" for kind, ev in ephemeral_events)
                )

                # Star payload validation via HTTP (mismatched message_id / NUL bytes -> 400)
                r_mismatch = await client.post(
                    "/momo/v1/space/star",
                    headers=auth,
                    json={"item_id": "msg:user-a", "starred": True, "message_id": "user-b"},
                )
                self.assertEqual(r_mismatch.status, 400)
                r_nul = await client.post(
                    "/momo/v1/space/star",
                    headers=auth,
                    json={"item_id": "msg:user-a", "starred": True, "content": "bad\x00body"},
                )
                self.assertEqual(r_nul.status, 400)

                # Thumbnail endpoint: EXIF orientation=6 (landscape 1200x600 raw -> portrait 240x480 thumb)
                import io as _io
                from PIL import Image as _Image

                img = _Image.new("RGB", (1200, 600), color=(40, 120, 200))
                exif = img.getexif()
                exif[274] = 6  # Orientation: Rotate 90 CW -> portrait after transpose
                raw_buf = _io.BytesIO()
                img.save(raw_buf, format="JPEG", exif=exif.tobytes())
                img_sha = conversation_store._store_deliverable_asset(gateway.attachment_assets, raw_buf.getvalue())

                r_thumb = await client.get(f"/momo/v1/space/thumb/{img_sha}", headers=auth)
                self.assertEqual(r_thumb.status, 200)
                self.assertEqual(r_thumb.headers.get("Content-Type"), "image/jpeg")
                self.assertIn("immutable", r_thumb.headers.get("Cache-Control", ""))
                thumb_bytes = await r_thumb.read()
                with _Image.open(_io.BytesIO(thumb_bytes)) as thumb_img:
                    w, h = thumb_img.size
                    self.assertEqual(h, 480)
                    self.assertEqual(w, 240)

                # Invalid sha -> 400; missing sha -> 404; query -> 400
                self.assertEqual((await client.get("/momo/v1/space/thumb/not-a-sha", headers=auth)).status, 400)
                self.assertEqual((await client.get(f"/momo/v1/space/thumb/{'f'*64}", headers=auth)).status, 404)
                self.assertEqual((await client.get(f"/momo/v1/space/thumb/{img_sha}?size=200", headers=auth)).status, 400)

    def test_pagination_base64_stripping_dedup_and_route_allowlist(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            store = _make_store(tmp)
            dup_sha = "d" * 64
            with store.db:
                for i in range(5):
                    sha = f"{i:064x}"
                    store.db.execute(
                        "INSERT INTO messages(id, role, content, created_at, attachments_json) VALUES(?,?,?,?,?)",
                        (
                            f"m-{i}",
                            "assistant",
                            f"第 {i} 张图",
                            1000.0 + i * 10,
                            json.dumps([{
                                "id": f"20000000-0000-0000-0000-00000000000{i}",
                                "name": f"img-{i}.png",
                                "kind": "image",
                                "media_type": "image/png",
                                "byte_count": 12000,
                                "asset_sha256": sha,
                                "preview": "A" * 8000,
                            }]),
                        ),
                    )
                # Duplicate image sent twice with same asset_sha256 (older one starred)
                store.db.execute(
                    "INSERT INTO messages(id, role, content, created_at, attachments_json) VALUES(?,?,?,?,?)",
                    (
                        "m-dup-old",
                        "assistant",
                        "旧重复图",
                        1200.0,
                        json.dumps([{"id": "30000000-0000-0000-0000-000000000001", "name": "dup.png", "kind": "image", "media_type": "image/png", "byte_count": 5000, "asset_sha256": dup_sha, "preview": "B" * 4000}]),
                    ),
                )
                store.db.execute(
                    "INSERT INTO messages(id, role, content, created_at, attachments_json) VALUES(?,?,?,?,?)",
                    (
                        "m-dup-new",
                        "assistant",
                        "新重复图",
                        1210.0,
                        json.dumps([{"id": "30000000-0000-0000-0000-000000000002", "name": "dup.png", "kind": "image", "media_type": "image/png", "byte_count": 5000, "asset_sha256": dup_sha, "preview": "B" * 4000}]),
                    ),
                )
            space_store.set_space_star(store.db, item_id="att:30000000-0000-0000-0000-000000000001", starred=True)

            p1 = space_store.list_space_items(store.db, limit=3)
            self.assertEqual(p1["total_count"], 6)
            self.assertTrue(p1["has_more"])
            self.assertIsNotNone(p1["next_cursor"])
            self.assertEqual(len(p1["items"]), 3)
            # Base64 preview MUST be stripped when asset_sha256 exists; thumb_sha256 populated
            for it in p1["items"]:
                self.assertNotIn("preview", it["attachment"])
                self.assertEqual(it["thumb_sha256"], it["attachment"]["asset_sha256"])
            # Starred older duplicate preserved instead of losing star
            self.assertEqual(p1["items"][0]["id"], "att:30000000-0000-0000-0000-000000000001")
            self.assertTrue(p1["items"][0]["starred"])

            p2 = space_store.list_space_items(store.db, limit=3, cursor=p1["next_cursor"])
            self.assertEqual(len(p2["items"]), 3)
            self.assertFalse(p2["has_more"])
            self.assertIsNone(p2["next_cursor"])
            self.assertEqual(len({it["id"] for it in p1["items"] + p2["items"]}), 6)

            # Route allowlist checks for cursor & thumb
            self.assertIsNotNone(rtc_transport.permitted_route("GET", f"/momo/v1/space?limit=60&cursor={p1['next_cursor']}"))
            self.assertIsNotNone(rtc_transport.permitted_route("GET", f"/momo/v1/space/thumb/{dup_sha}"))
            self.assertIsNone(rtc_transport.permitted_route("GET", "/momo/v1/space/thumb/bad"))
            self.assertIsNone(rtc_transport.permitted_route("POST", f"/momo/v1/space/thumb/{dup_sha}"))
            self.assertIn("If-None-Match", access_server._PASSTHROUGH_HEADERS)
            store.db.close()

    def test_deep_pagination_consistent_total_count_and_page_scoped_disk_reads(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            store = _make_store(tmp)
            assets = tmp / "assets"
            assets.mkdir()
            # Insert 250 real docs + 60 recording-only messages to ensure cursor pagination never truncates
            # and `total_count` stays identical across every page.
            shas = []
            with store.db:
                for i in range(250):
                    sha = f"{(i + 1):064x}"
                    shas.append(sha)
                    (assets / sha).write_text(f"# 文档 {i}\n正文内容 {i}", encoding="utf-8")
                    store.db.execute(
                        "INSERT INTO messages(id, role, content, created_at, attachments_json) VALUES(?,?,?,?,?)",
                        (
                            f"m-doc-{i}",
                            "assistant",
                            "",
                            1000.0 + i,
                            json.dumps([{
                                "id": f"40000000-0000-0000-0000-{i:012d}",
                                "name": f"doc-{i}.md",
                                "kind": "document",
                                "media_type": "text/markdown",
                                "byte_count": 64,
                                "asset_sha256": sha,
                            }]),
                        ),
                    )
                for r in range(60):
                    store.db.execute(
                        "INSERT INTO messages(id, role, content, created_at, attachments_json) VALUES(?,?,?,?,?)",
                        (
                            f"m-rec-{r}",
                            "user",
                            "录音",
                            1300.0 + r,
                            json.dumps([{"id": f"50000000-0000-0000-0000-{r:012d}", "name": "rec", "kind": "recording", "recording": {"source_id": f"src-{r}"}}]),
                        ),
                    )

            read_shas: list[str] = []
            orig_read = space_store._read_bounded_asset_text

            def _spy_read(asset_dir, sha, max_bytes=24_576):
                if sha:
                    read_shas.append(sha)
                return orig_read(asset_dir, sha, max_bytes=max_bytes)

            with space_store._ASSET_META_LOCK:
                space_store._ASSET_META_CACHE.clear()
            try:
                space_store._read_bounded_asset_text = _spy_read
                p1 = space_store.list_space_items(store.db, asset_directory=assets, limit=10)
                self.assertEqual(p1["total_count"], 250)
                self.assertEqual(len(p1["items"]), 10)
                # Page-scoped hydration: must only touch the 10 items on page 1, NOT all 250!
                self.assertEqual(len(read_shas), 10)

                p2 = space_store.list_space_items(store.db, asset_directory=assets, limit=10, cursor=p1["next_cursor"])
                self.assertEqual(p2["total_count"], 250)
                self.assertEqual(len(p2["items"]), 10)
                self.assertEqual(len(read_shas), 20)
                self.assertEqual(len({it["id"] for it in p1["items"] + p2["items"]}), 20)
            finally:
                space_store._read_bounded_asset_text = orig_read

            # Broken symlink in thumb cache directory must be rejected, not followed.
            thumbs = tmp / "thumbs"
            thumbs.mkdir()
            broken_sha = "e" * 64
            (thumbs / f"{broken_sha}.jpg").symlink_to(tmp / "nonexistent-target.jpg")
            self.assertIsNone(space_store.ensure_space_thumbnail(assets, thumbs, broken_sha))
            store.db.close()


if __name__ == "__main__":
    unittest.main()

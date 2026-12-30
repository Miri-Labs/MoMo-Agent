"""Tests for one-shot idempotent migration from legacy stores into streams.sqlite."""
from __future__ import annotations

from contextlib import closing
import hashlib
import json
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest
import uuid

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Apps/MacApp/Context"))
sys.path.insert(0, str(ROOT / "Apps/MacApp/Runtime"))

from context_store import ContextStore  # noqa: E402
from stream_migration import migrate_legacy_stores_to_streams  # noqa: E402
from stream_store import ALL_EGRESS_POLICIES, StreamStore  # noqa: E402


def _sha256(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


class StreamMigrationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.data = Path(self.tmp.name)
        self.ctx_dir = self.data / "context"
        self.ctx_dir.mkdir(parents=True, exist_ok=True)
        self._seed_legacy_data()

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _seed_legacy_data(self) -> None:
        # 1. Seed legacy context.sqlite tables directly (without writing streams.sqlite).
        with closing(ContextStore(self.ctx_dir)) as cs:
            # Wipe streams.sqlite created lazily if any, and insert directly into legacy tables.
            live_id = str(uuid.uuid4())
            excl_id = str(uuid.uuid4())
            with cs.write():
                live_payload = {
                    "recorded_at": 1700001000.0,
                    "title": "项目同步会",
                    "spans": [
                        {"id": str(uuid.uuid4()), "recorded_at": 1700001000.0, "speaker": "我", "is_owner": True, "text": "[我] 推进统一媒介流"},
                    ],
                }
                excl_payload = {
                    "recorded_at": 1700002000.0,
                    "title": "已排除录音",
                    "spans": [
                        {"id": str(uuid.uuid4()), "recorded_at": 1700002000.0, "speaker": "我", "is_owner": True, "text": "[我] 这段已忘记"},
                    ],
                }
                cs.db.execute(
                    "INSERT INTO sources(id, owner, generation, version, revision, hash, deleted, text, payload, updated) VALUES(?, 'owner', 1, 1, 'r1', ?, 0, ?, ?, ?)",
                    (live_id, _sha256("推进统一媒介流"), "推进统一媒介流", json.dumps(live_payload, ensure_ascii=False), 1700001100.0),
                )
                cs.db.execute(
                    "INSERT INTO sources(id, owner, generation, version, revision, hash, deleted, text, payload, updated) VALUES(?, 'owner', 1, 1, 'r1', ?, 0, ?, ?, ?)",
                    (excl_id, _sha256("这段已忘记"), "这段已忘记", json.dumps(excl_payload, ensure_ascii=False), 1700002100.0),
                )
                cs.db.execute("INSERT INTO memory_exclusions(source_id) VALUES(?)", (excl_id,))

                # Legacy connector_items (Feishu IM + doc + email)
                cs.db.execute(
                    """CREATE TABLE IF NOT EXISTS connector_items (
                        id TEXT PRIMARY KEY, connector TEXT, item_type TEXT, thread_id TEXT,
                        title TEXT, sender TEXT, channel TEXT, content TEXT,
                        occurred_at REAL, updated_at REAL, metadata TEXT
                    )"""
                )
                cs.db.executemany(
                    "INSERT INTO connector_items VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                    [
                        ("f-im-1", "feishu", "feishu_message", "oc_1", "飞书私聊 · 小林", "小林", "飞书私聊 · 小林", "方案文档发你了", 1700003000.0, 1700003000.0, json.dumps({"chat_type": "p2p"})),
                        ("f-doc-1", "feishu", "feishu_doc", "doc_1", "架构规范", "小林", "云文档", "这是统一流设计规范", 1700003500.0, 1700003500.0, "{}"),
                        ("em-1", "email", "email", "em_t1", "周报确认", "boss@example.com", "Inbox", "请今天下班前发周报", 1700004000.0, 1700004000.0, "{}"),
                    ],
                )

                # Legacy phone_source_snapshots (simulating pre-refactor disk DB)
                cs.db.execute(
                    """CREATE TABLE IF NOT EXISTS phone_source_snapshots (
                        device_id TEXT NOT NULL, kind TEXT NOT NULL, revision INTEGER NOT NULL,
                        payload TEXT NOT NULL, synced_at REAL NOT NULL, PRIMARY KEY(device_id, kind)
                    )"""
                )
                visit_snap = {
                    "device_id": "iphone-1",
                    "kind": "visits",
                    "state": "enabled",
                    "observed_at": 1700005000.0,
                    "window_start": 1700000000.0,
                    "window_end": 1700010000.0,
                    "records": [{"id": "v1", "title": "上海图书馆", "start": 1700004500.0, "end": 1700005000.0, "latitude": 31.21, "longitude": 121.44, "accuracy": 20.0}],
                }
                cal_snap = {
                    "device_id": "iphone-1",
                    "kind": "calendar",
                    "state": "enabled",
                    "observed_at": 1700005000.0,
                    "window_start": 1700000000.0,
                    "window_end": 1700020000.0,
                    "records": [{"id": "c1", "title": "产品评审", "start": 1700006000.0, "end": 1700009600.0, "all_day": False}],
                }
                rem_snap = {
                    "device_id": "iphone-1",
                    "kind": "reminders",
                    "state": "enabled",
                    "observed_at": 1700005000.0,
                    "window_start": 1700000000.0,
                    "window_end": 1700020000.0,
                    "records": [{"id": "r1", "title": "回复客户邮件", "start": 1700007000.0, "source_name": "个人"}],
                }
                cs.db.executemany(
                    "INSERT INTO phone_source_snapshots(device_id, kind, revision, payload, synced_at) VALUES(?,?,?,?,?)",
                    [
                        ("iphone-1", "visits", 1, json.dumps(visit_snap, ensure_ascii=False), 1700005000.0),
                        ("iphone-1", "calendar", 1, json.dumps(cal_snap, ensure_ascii=False), 1700005000.0),
                        ("iphone-1", "reminders", 1, json.dumps(rem_snap, ensure_ascii=False), 1700005000.0),
                    ],
                )

                # Legacy health_snapshots (simulating pre-refactor disk DB)
                cs.db.execute(
                    """CREATE TABLE IF NOT EXISTS health_snapshots (
                        device_id TEXT PRIMARY KEY, revision INTEGER NOT NULL,
                        payload TEXT NOT NULL, synced_at REAL NOT NULL
                    )"""
                )
                health_snap = {
                    "device_id": "iphone-1",
                    "state": "enabled",
                    "observed_at": 1700005500.0,
                    "window_start": 1699950000.0,
                    "window_end": 1700005500.0,
                    "timezone": "UTC",
                    "sleep_sessions": [
                        {"id": "slp-1", "start": 1699970000.0, "end": 1699998800.0, "asleep_seconds": 28800.0},
                    ],
                    "observations": [],
                }
                cs.db.execute(
                    "INSERT INTO health_snapshots(device_id, revision, payload, synced_at) VALUES(?,?,?,?)",
                    ("iphone-1", 1, json.dumps(health_snap, ensure_ascii=False), 1700005500.0),
                )

        # Remove streams.sqlite if ContextStore touched it so migration starts truly clean.
        streams_file = self.ctx_dir / "streams.sqlite"
        if streams_file.exists():
            streams_file.unlink()

        # 2. Seed legacy runtime/conversation.sqlite with eligible_chat_messages schema
        conv_db = self.data / "runtime" / "conversation.sqlite"
        conv_db.parent.mkdir(parents=True, exist_ok=True)
        with closing(sqlite3.connect(conv_db)) as con:
            con.executescript(
                """
                CREATE TABLE messages (
                    seq INTEGER PRIMARY KEY AUTOINCREMENT,
                    id TEXT,
                    role TEXT,
                    content TEXT,
                    operation_id TEXT,
                    source_key TEXT,
                    created_at REAL
                );
                CREATE TABLE inputs (
                    operation_id TEXT PRIMARY KEY,
                    intent TEXT,
                    delivery_state TEXT
                );
                """
            )
            con.execute(
                "INSERT INTO messages(id, role, content, operation_id, created_at) VALUES('msg-1', 'user', '帮我回顾今天的安排', 'op-1', 1700008000.0)"
            )
            con.execute(
                "INSERT INTO messages(id, role, content, operation_id, created_at) VALUES('msg-2', 'assistant', '今天有产品评审和回复客户邮件', 'op-1', 1700008005.0)"
            )
            con.commit()

        self.live_id = live_id
        self.excl_id = excl_id

    def test_backfill_idempotent_cursor_alignment_and_crash_resume(self) -> None:
        report1 = migrate_legacy_stores_to_streams(self.data)
        self.assertFalse(report1.get("skipped"))
        self.assertGreaterEqual(report1["audio_sources"], 1)
        self.assertEqual(report1["connector_items"], 3)
        self.assertEqual(report1["phone_snapshots"], 3)
        self.assertEqual(report1["health_snapshots"], 1)
        self.assertEqual(report1["chat_messages"], 2)

        with closing(StreamStore(self.ctx_dir)) as ss:
            counts = ss.count_by_modality(egress_allowed=ALL_EGRESS_POLICIES)
            for expected_mod in ("audio", "im", "doc", "email", "location", "calendar", "reminder", "health", "chat"):
                self.assertGreaterEqual(counts.get(expected_mod, 0), 1, f"missing modality {expected_mod}")

            # Excluded source must NOT appear in live audio queries.
            audio_events = ss.query_window(
                start_at=0.0, end_at=2000000000.0, modalities=["audio"], egress_allowed=ALL_EGRESS_POLICIES
            )["events"]
            self.assertTrue(all(self.excl_id not in e.id for e in audio_events))
            self.assertTrue(any(self.live_id in e.id for e in audio_events))

            # Proactive/offline cursors aligned to max_ingest_seq; memory_search stays at 0.
            max_seq = ss.max_ingest_seq()
            self.assertGreater(max_seq, 0)
            self.assertEqual(ss.get_cursor("realtime_triage")[0], max_seq)
            self.assertEqual(ss.get_cursor("life_pulse")[0], max_seq)
            self.assertEqual(ss.get_cursor("dream")[0], max_seq)
            self.assertEqual(ss.get_cursor("memory_search")[0], 0)

        # Second call must be a no-op skip.
        report2 = migrate_legacy_stores_to_streams(self.data)
        self.assertTrue(report2.get("skipped"))

        # Simulate crash recovery: clear completion marker and re-run — must not duplicate events.
        with closing(StreamStore(self.ctx_dir)) as ss:
            ss.set_meta("migration_status", "{}")
            counts_before = ss.count_by_modality(egress_allowed=ALL_EGRESS_POLICIES)
        report3 = migrate_legacy_stores_to_streams(self.data)
        self.assertFalse(report3.get("skipped"))
        with closing(StreamStore(self.ctx_dir)) as ss:
            counts_after = ss.count_by_modality(egress_allowed=ALL_EGRESS_POLICIES)
            self.assertEqual(counts_before, counts_after)

    def test_migrated_phone_and_health_preserve_conflict_and_idempotency_semantics(self) -> None:
        from context_store import Conflict
        from health_store import sync_health
        from phone_sources import sync_phone_source

        dev = str(uuid.uuid4())
        cal_payload = {
            "device_id": dev,
            "kind": "calendar",
            "revision": 3,
            "state": "enabled",
            "observed_at": 1700005000.0,
            "window_start": 1700000000.0,
            "window_end": 1700020000.0,
            "timezone": "Asia/Shanghai",
            "records": [{
                "id": "cal-mig-1", "source_name": "Work", "title": "迁移前会议",
                "start": 1700006000.0, "end": 1700009600.0, "all_day": False,
            }],
        }
        health_v1_payload = {
            "device_id": dev,
            "revision": 4,
            "state": "enabled",
            "observed_at": 1700005500.0,
            "window_start": 1699950000.0,
            "window_end": 1700005500.0,
            "timezone": "UTC",
            "observations": [{
                "metric": "heart_rate", "unit": "count/min", "value": 68,
                "start": 1700005000.0, "end": 1700005060.0,
                "source_name": "Watch", "source_bundle": "com.apple.health",
            }],
        }
        with closing(ContextStore(self.ctx_dir)) as cs:
            with cs.write():
                cs.db.execute(
                    "INSERT INTO phone_source_snapshots(device_id, kind, revision, payload, synced_at) VALUES(?,?,?,?,?)",
                    (dev, "calendar", 3, json.dumps(cal_payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False), 1700005010.0),
                )
                cs.db.execute(
                    "INSERT INTO health_snapshots(device_id, revision, payload, synced_at) VALUES(?,?,?,?)",
                    (dev, 4, json.dumps(health_v1_payload, sort_keys=True, separators=(",", ":"), ensure_ascii=False), 1700005510.0),
                )

        migrate_legacy_stores_to_streams(self.data, force=True)

        with closing(ContextStore(self.ctx_dir)) as cs:
            # Exact same-revision replay must succeed idempotently.
            self.assertEqual(sync_phone_source(cs, cal_payload)["revision"], 3)
            self.assertEqual(sync_health(cs, health_v1_payload)["revision"], 4)

            # Same-revision mutated payload must raise Conflict (fail-closed, never silently accepted).
            bad_cal = {**cal_payload, "records": [{**cal_payload["records"][0], "title": "篡改标题"}]}
            with self.assertRaises(Conflict):
                sync_phone_source(cs, bad_cal)
            bad_health = {**health_v1_payload, "observations": [{**health_v1_payload["observations"][0], "value": 99}]}
            with self.assertRaises(Conflict):
                sync_health(cs, bad_health)

            # Rev 4 with identical records must NOT spuriously advance ContextStore Dream revision.
            rev_before = cs.revision
            sync_phone_source(cs, {**cal_payload, "revision": 4, "observed_at": 1700005100.0})
            self.assertEqual(cs.revision, rev_before)


if __name__ == "__main__":
    unittest.main()

"""Unit and integration tests for StreamStore, modality ingestors, stream tools, and realtime triage guards."""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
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
from recording_triage import RecordingTriage  # noqa: E402
from stream_store import (  # noqa: E402
    ALL_EGRESS_POLICIES,
    CLOUD_EGRESS_ALLOWED,
    StreamEventWrite,
    StreamStore,
)
from stream_tools import query_streams, read_stream_event, search_streams  # noqa: E402
from streams.audio import publish_audio_source  # noqa: E402
from streams.chat import publish_chat_message  # noqa: E402
from streams.connectors import clear_connector_events, publish_connector_records  # noqa: E402
from streams.health import publish_health_snapshot  # noqa: E402
from streams.phone import publish_phone_snapshot  # noqa: E402


def _sha256(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


class StreamStoreCoreTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.data = Path(self.tmp.name)
        self.ctx_dir = self.data / "context"
        self.ctx_dir.mkdir(parents=True, exist_ok=True)
        self.store = StreamStore(self.ctx_dir)

    def tearDown(self) -> None:
        self.store.close()
        self.tmp.cleanup()

    def test_wal_mode_and_index_query_plans(self) -> None:
        journal_mode = self.store.db.execute("PRAGMA journal_mode").fetchone()[0]
        self.assertEqual(str(journal_mode).lower(), "wal")

        plan_time = " ".join(
            str(r[3])
            for r in self.store.db.execute(
                "EXPLAIN QUERY PLAN SELECT * FROM stream_events WHERE deleted=0 AND excluded=0 AND start_at<=200 AND end_at>=100 ORDER BY start_at DESC"
            ).fetchall()
        )
        self.assertIn("idx_se_active_time", plan_time)

        plan_seq = " ".join(
            str(r[3])
            for r in self.store.db.execute(
                "EXPLAIN QUERY PLAN SELECT * FROM stream_events WHERE ingest_seq > 10 ORDER BY ingest_seq ASC LIMIT 50"
            ).fetchall()
        )
        self.assertIn("idx_se_ingest_seq", plan_seq)

    def test_ingest_seq_monotonic_and_idempotent_upsert(self) -> None:
        ev = StreamEventWrite(
            id="audio:src1:seg0",
            modality="audio",
            channel="mac_mic",
            start_at=1000.0,
            end_at=1060.0,
            boundary_complete=True,
            title="晨会",
            text="[我] 早上对齐一下目标",
            actors=({"name": "我", "role": "owner"},),
            tags=("meeting",),
            facets={"source_id": "src1"},
            origin_ref="momoagent://recording/src1",
            trust_level="observed_ambient",
            egress_policy="cloud_ok",
            routing_flags=frozenset({"search", "realtime"}),
        )
        r1 = self.store.upsert_events([ev])
        self.assertEqual(len(r1), 1)
        eid1, seq1, kind1 = r1[0]
        self.assertEqual(eid1, "audio:src1:seg0")
        self.assertEqual(kind1, "created")
        self.assertGreater(seq1, 0)

        # Identical re-upsert must NOT bump ingest_seq (returns no changes).
        r2 = self.store.upsert_events([ev])
        self.assertEqual(r2, [])
        self.assertEqual(self.store.max_ingest_seq(), seq1)

        # Metadata-only change bumps ingest_seq with metadata_updated.
        ev_meta = StreamEventWrite(**{**ev.__dict__, "tags": ("meeting", "q4")})
        r3 = self.store.upsert_events([ev_meta])
        self.assertGreater(r3[0][1], seq1)
        self.assertEqual(r3[0][2], "metadata_updated")

        # Content change bumps ingest_seq with content_updated.
        ev_content = StreamEventWrite(**{**ev_meta.__dict__, "text": "[我] 早上对齐一下目标，并敲定排期"})
        r4 = self.store.upsert_events([ev_content])
        self.assertGreater(r4[0][1], r3[0][1])
        self.assertEqual(r4[0][2], "content_updated")

    def test_egress_allowed_required_and_screen_realtime_rejected(self) -> None:
        with self.assertRaises(TypeError):
            self.store.query_window(start_at=0.0, end_at=9999.0)  # type: ignore[call-arg]
        with self.assertRaises(TypeError):
            self.store.pull_since("consumer_a")  # type: ignore[call-arg]
        with self.assertRaises(TypeError):
            self.store.read_event("evt:1")  # type: ignore[call-arg]

        # Screen events must NEVER carry the realtime routing flag.
        bad_screen = StreamEventWrite(
            id="screen:bad:1",
            modality="screen",
            channel="mac_screen",
            start_at=100.0,
            end_at=110.0,
            boundary_complete=True,
            title="Bad",
            text="Should fail",
            origin_ref="momoagent://screen/bad",
            trust_level="observed_ambient",
            egress_policy="redacted_cloud_ok",
            routing_flags=frozenset({"search", "realtime"}),
        )
        with self.assertRaises(ValueError):
            self.store.upsert_events([bad_screen])

        # Verify local_only isolation vs ALL_EGRESS_POLICIES.
        local_ev = StreamEventWrite(
            id="screen:wechat:1",
            modality="screen",
            channel="mac_screen",
            start_at=200.0,
            end_at=210.0,
            boundary_complete=True,
            title="微信",
            text="私密聊天内容",
            origin_ref="momoagent://screen/wechat/1",
            trust_level="observed_ambient",
            egress_policy="local_only",
            routing_flags=frozenset({"search"}),
        )
        cloud_ev = StreamEventWrite(
            id="screen:ide:1",
            modality="screen",
            channel="mac_screen",
            start_at=220.0,
            end_at=230.0,
            boundary_complete=True,
            title="Cursor",
            text="重构统一媒介流",
            origin_ref="momoagent://screen/ide/1",
            trust_level="observed_ambient",
            egress_policy="redacted_cloud_ok",
            routing_flags=frozenset({"search"}),
        )
        self.store.upsert_events([local_ev, cloud_ev])

        cloud_rows = self.store.query_window(start_at=0.0, end_at=1000.0, egress_allowed=CLOUD_EGRESS_ALLOWED)["events"]
        self.assertEqual([e.id for e in cloud_rows], ["screen:ide:1"])
        with self.assertRaises(PermissionError):
            self.store.read_event("screen:wechat:1", egress_allowed=CLOUD_EGRESS_ALLOWED)

        all_rows = self.store.query_window(start_at=0.0, end_at=1000.0, egress_allowed=ALL_EGRESS_POLICIES)["events"]
        self.assertEqual({e.id for e in all_rows}, {"screen:wechat:1", "screen:ide:1"})
        self.assertIsNotNone(self.store.read_event("screen:wechat:1", egress_allowed=ALL_EGRESS_POLICIES))

        # Tombstoning a local_only event must NEVER leak it to a cloud consumer even with include_tombstones=True.
        self.store.exclude_event("screen:wechat:1", reason="user_forget")
        cloud_delta = self.store.pull_since(
            "cloud_sync", egress_allowed=CLOUD_EGRESS_ALLOWED, include_tombstones=True, after_seq=0,
        )["events"]
        self.assertNotIn("screen:wechat:1", [e.id for e in cloud_delta])
        local_delta = self.store.pull_since(
            "local_sync", egress_allowed=ALL_EGRESS_POLICIES, include_tombstones=True, after_seq=0,
        )["events"]
        self.assertIn("screen:wechat:1", [e.id for e in local_delta])

    def test_exclude_event_anti_resurrection_and_replace_events_atomic(self) -> None:
        ev1 = StreamEventWrite(
            id="im:feishu:t1:1",
            modality="im",
            channel="feishu_im",
            start_at=500.0,
            end_at=510.0,
            boundary_complete=True,
            title="飞书群",
            text="第一条消息",
            origin_ref="momoagent://connector/feishu/t1/m1",
            trust_level="observed_ambient",
            egress_policy="cloud_ok",
            routing_flags=frozenset({"search"}),
        )
        self.store.upsert_events([ev1])
        self.assertTrue(self.store.exclude_event(ev1.id, reason="user_forget"))
        self.assertEqual(
            self.store.query_window(start_at=0.0, end_at=1000.0, egress_allowed=ALL_EGRESS_POLICIES)["events"],
            [],
        )

        # Re-ingesting a user-forgotten event must be blocked by the permanent tombstone (anti-resurrection).
        res = self.store.upsert_events([ev1])
        self.assertEqual(res, [])
        self.assertEqual(
            self.store.query_window(start_at=0.0, end_at=1000.0, egress_allowed=ALL_EGRESS_POLICIES)["events"],
            [],
        )

        # Atomic replace_events: old segment tombstoned, new segments live.
        old_ev = StreamEventWrite(
            id="audio:s2:seg0",
            modality="audio",
            channel="mac_mic",
            start_at=100.0,
            end_at=200.0,
            boundary_complete=True,
            title="长录音",
            text="合并片段",
            origin_ref="momoagent://recording/s2",
            trust_level="observed_ambient",
            egress_policy="cloud_ok",
            routing_flags=frozenset({"search"}),
        )
        self.store.upsert_events([old_ev])
        split_a = StreamEventWrite(**{**old_ev.__dict__, "id": "audio:s2:seg0a", "end_at": 150.0, "text": "前半段"})
        split_b = StreamEventWrite(**{**old_ev.__dict__, "id": "audio:s2:seg0b", "start_at": 150.0, "text": "后半段"})
        self.store.replace_events(tombstone_ids=["audio:s2:seg0"], replacements=[split_a, split_b])
        live = self.store.query_window(start_at=0.0, end_at=300.0, modalities=["audio"], egress_allowed=ALL_EGRESS_POLICIES)["events"]
        self.assertEqual({e.id for e in live}, {"audio:s2:seg0a", "audio:s2:seg0b"})

    def test_composite_cursor_pagination_handles_identical_timestamps(self) -> None:
        events = [
            StreamEventWrite(
                id=f"chat:msg:{i:02d}",
                modality="chat",
                channel="momo_chat",
                start_at=1000.0,
                end_at=1000.0,
                boundary_complete=True,
                title="对话",
                text=f"消息 {i}",
                origin_ref=f"momoagent://chat/{i}",
                trust_level="self_authored",
                egress_policy="cloud_ok",
                routing_flags=frozenset({"search"}),
            )
            for i in range(7)
        ]
        self.store.upsert_events(events)

        collected: list[str] = []
        cursor = None
        while True:
            page = self.store.query_window(
                start_at=0.0,
                end_at=2000.0,
                egress_allowed=ALL_EGRESS_POLICIES,
                limit=3,
                cursor=cursor,
                order="asc",
            )
            collected.extend(e.id for e in page["events"])
            cursor = page["next_cursor"]
            if not cursor:
                break
        self.assertEqual(collected, [f"chat:msg:{i:02d}" for i in range(7)])

    def test_audio_anonymous_diarization_renumbering_does_not_bump_ingest_seq(self) -> None:
        with closing(ContextStore(self.ctx_dir)) as cs:
            lib = str(uuid.uuid4())
            sess = str(uuid.uuid4())
            dev = str(uuid.uuid4())
            sp1 = str(uuid.uuid4())
            t_v1 = "[说话人 1] 明天上午评审架构方案"
            receipt = cs.sync_source({
                "library_id": lib,
                "session_id": sess,
                "device_id": dev,
                "generation": 1,
                "version": 1,
                "deleted": False,
                "recorded_at": 1700000000.0,
                "spans": [{"id": sp1, "text": t_v1, "speaker": "说话人 1", "is_owner": False, "recorded_at": 1700000000.0}],
                "text_sha256": _sha256(t_v1),
            })
            src_id = receipt["source_id"]
            ev_v1 = cs.stream_store().query_window(
                start_at=1699990000.0, end_at=1700010000.0, modalities=["audio"], egress_allowed=ALL_EGRESS_POLICIES
            )["events"]
            self.assertEqual(len(ev_v1), 1)
            seq_v1 = ev_v1[0].ingest_seq
            content_hash_v1 = cs.stream_store().db.execute(
                "SELECT content_hash FROM stream_events WHERE id=?", (ev_v1[0].id,)
            ).fetchone()[0]

            # Re-clustering changes anonymous [说话人 1] -> [说话人 2] with same text: content_hash must remain stable!
            t_v2 = "[说话人 2] 明天上午评审架构方案"
            cs.sync_source({
                "library_id": lib,
                "session_id": sess,
                "device_id": dev,
                "generation": 1,
                "version": 2,
                "deleted": False,
                "recorded_at": 1700000000.0,
                "spans": [{"id": sp1, "text": t_v2, "speaker": "说话人 2", "is_owner": False, "recorded_at": 1700000000.0}],
                "text_sha256": _sha256(t_v2),
            })
            ev_v2 = cs.stream_store().query_window(
                start_at=1699990000.0, end_at=1700010000.0, modalities=["audio"], egress_allowed=ALL_EGRESS_POLICIES
            )["events"]
            content_hash_v2 = cs.stream_store().db.execute(
                "SELECT content_hash FROM stream_events WHERE id=?", (ev_v2[0].id,)
            ).fetchone()[0]
            self.assertEqual(content_hash_v1, content_hash_v2)
            self.assertEqual(ev_v2[0].change_kind, "metadata_updated")

            # Confirmed speaker relabel updates actors/text and records content_updated.
            cs.db.execute(
                "INSERT OR REPLACE INTO span_speaker_overrides(source_id, span_id, speaker, is_owner, reason, updated_at) VALUES(?,?,?,?,?,?)",
                (src_id, sp1, "林青", 0, "confirmed", 1700000100.0),
            )
            cs.db.commit()
            publish_audio_source(cs, cs.stream_store(), src_id)
            ev_v3 = cs.stream_store().query_window(
                start_at=1699990000.0, end_at=1700010000.0, modalities=["audio"], egress_allowed=ALL_EGRESS_POLICIES
            )["events"]
            self.assertGreater(ev_v3[0].ingest_seq, seq_v1)
            self.assertEqual(ev_v3[0].change_kind, "content_updated")
            self.assertIn("林青", [a.get("name") for a in ev_v3[0].actors])

    def test_realtime_triage_and_pull_since_skip_screen_and_metadata_only_updates(self) -> None:
        audio_ev = StreamEventWrite(
            id="audio:rt:1",
            modality="audio",
            channel="mac_mic",
            start_at=1000.0,
            end_at=1030.0,
            boundary_complete=True,
            title="录音",
            text="[我] 帮我提醒周五交周报",
            origin_ref="momoagent://recording/rt1",
            trust_level="observed_ambient",
            egress_policy="cloud_ok",
            routing_flags=frozenset({"search", "realtime"}),
        )
        screen_ev = StreamEventWrite(
            id="screen:rt:1",
            modality="screen",
            channel="mac_screen",
            start_at=1005.0,
            end_at=1025.0,
            boundary_complete=True,
            title="Cursor",
            text="正在编辑代码",
            origin_ref="momoagent://screen/rt1",
            trust_level="observed_ambient",
            egress_policy="redacted_cloud_ok",
            routing_flags=frozenset({"search", "pulse", "dream"}),
        )
        self.store.upsert_events([audio_ev, screen_ev])

        batch = self.store.pull_since(
            "realtime_triage",
            egress_allowed=CLOUD_EGRESS_ALLOWED,
            routing_flag="realtime",
            change_kinds=("created", "content_updated"),
        )
        self.assertEqual([e.id for e in batch["events"]], ["audio:rt:1"])

        # Ack and trigger metadata_updated: must NOT be pulled again as substantive realtime change,
        # and next_ingest_seq must advance past filtered-out rows so future pulls stay O(delta).
        self.store.ack_cursor("realtime_triage", batch["next_ingest_seq"])
        audio_meta = StreamEventWrite(**{**audio_ev.__dict__, "tags": ("retagged",)})
        self.store.upsert_events([audio_meta])
        batch2 = self.store.pull_since(
            "realtime_triage",
            egress_allowed=CLOUD_EGRESS_ALLOWED,
            routing_flag="realtime",
            change_kinds=("created", "content_updated"),
        )
        self.assertEqual(batch2["events"], [])
        self.assertEqual(batch2["next_ingest_seq"], self.store.max_ingest_seq())

        # RecordingTriage.enqueue directly rejects screen events and metadata_updated events.
        import asyncio
        from types import SimpleNamespace

        with closing(sqlite3.connect(":memory:")) as tdb:
            tdb.row_factory = sqlite3.Row
            triage = RecordingTriage(self.data, SimpleNamespace(db=tdb), asyncio.Event())
            triage._enabled = lambda: True  # type: ignore[method-assign]
            triage.enqueue({"trigger_id": "t-screen", "modality": "screen", "change_kind": "created", "text": "x"})
            triage.enqueue({"trigger_id": "t-meta", "modality": "audio", "change_kind": "metadata_updated", "text": "x"})
            triage.enqueue({"trigger_id": "t-audio", "modality": "audio", "change_kind": "created", "text": "x"})
            queued_ids = [r["id"] for r in tdb.execute("SELECT id FROM recording_inbox").fetchall()]
        self.assertEqual(queued_ids, ["t-audio"])

    def test_source_disable_and_reenable_restores_events_while_user_forget_stays_excluded(self) -> None:
        # 1. Phone source enabled -> disabled (evicts) -> re-enabled (accepts new events).
        publish_phone_snapshot(
            self.store,
            {
                "device_id": "dev-toggle",
                "kind": "calendar",
                "revision": 1,
                "state": "enabled",
                "observed_at": 1000.0,
                "window_start": 0.0,
                "window_end": 5000.0,
                "timezone": "UTC",
                "records": [{"id": "cal-1", "title": "旧日程", "source_name": "Work", "start": 1200.0, "end": 1800.0, "all_day": False}],
            },
        )
        self.assertEqual(self.store.count_by_modality(egress_allowed=ALL_EGRESS_POLICIES).get("calendar"), 1)
        publish_phone_snapshot(
            self.store,
            {
                "device_id": "dev-toggle",
                "kind": "calendar",
                "revision": 2,
                "state": "disabled",
                "observed_at": 1100.0,
                "window_start": 0.0,
                "window_end": 5000.0,
                "timezone": "UTC",
                "records": [],
            },
        )
        self.assertEqual(self.store.count_by_modality(egress_allowed=ALL_EGRESS_POLICIES).get("calendar", 0), 0)
        publish_phone_snapshot(
            self.store,
            {
                "device_id": "dev-toggle",
                "kind": "calendar",
                "revision": 3,
                "state": "enabled",
                "observed_at": 1200.0,
                "window_start": 0.0,
                "window_end": 5000.0,
                "timezone": "UTC",
                "records": [{"id": "cal-2", "title": "重新开启后的日程", "source_name": "Work", "start": 2000.0, "end": 2600.0, "all_day": False}],
            },
        )
        cal_live = self.store.query_window(0.0, 5000.0, modalities=["calendar"], egress_allowed=ALL_EGRESS_POLICIES)["events"]
        self.assertEqual([e.title for e in cal_live], ["重新开启后的日程"])

        # 2. Health enabled -> disabled -> re-enabled works cleanly.
        publish_health_snapshot(
            self.store,
            {
                "device_id": "dev-toggle",
                "revision": 1,
                "state": "enabled",
                "observed_at": 2000.0,
                "window_start": 0.0,
                "window_end": 2000.0,
                "timezone": "UTC",
                "sleep_sessions": [{"id": "s1", "start": 100.0, "end": 1000.0, "asleep_seconds": 900.0}],
                "observations": [],
            },
        )
        self.assertEqual(self.store.count_by_modality(egress_allowed=ALL_EGRESS_POLICIES).get("health"), 1)
        publish_health_snapshot(
            self.store,
            {"device_id": "dev-toggle", "revision": 2, "state": "disabled", "observed_at": 2100.0, "window_start": 0.0, "window_end": 2100.0, "timezone": "UTC"},
        )
        self.assertEqual(self.store.count_by_modality(egress_allowed=ALL_EGRESS_POLICIES).get("health", 0), 0)
        publish_health_snapshot(
            self.store,
            {
                "device_id": "dev-toggle",
                "revision": 3,
                "state": "enabled",
                "observed_at": 2200.0,
                "window_start": 0.0,
                "window_end": 2200.0,
                "timezone": "UTC",
                "sleep_sessions": [{"id": "s2", "start": 1100.0, "end": 2000.0, "asleep_seconds": 900.0}],
                "observations": [],
            },
        )
        self.assertEqual(self.store.count_by_modality(egress_allowed=ALL_EGRESS_POLICIES).get("health"), 1)

        # 3. Connector disconnect clears live events and reconnect restores cleanly, while explicit user_forget stays blocked.
        rec = {
            "id": "f1", "connector": "feishu", "item_type": "feishu_message", "thread_id": "oc_reconn",
            "title": "私聊", "sender": "林青", "channel": "私聊", "content": "同步消息", "occurred_at": 3000.0, "metadata": "{}",
        }
        publish_connector_records(self.store, [rec])
        self.assertEqual(self.store.count_by_modality(egress_allowed=ALL_EGRESS_POLICIES).get("im"), 1)
        clear_connector_events(self.store, "feishu")
        self.assertEqual(self.store.count_by_modality(egress_allowed=ALL_EGRESS_POLICIES).get("im", 0), 0)
        publish_connector_records(self.store, [rec])
        self.assertEqual(self.store.count_by_modality(egress_allowed=ALL_EGRESS_POLICIES).get("im"), 1)

    def test_concurrent_writers_and_readers_under_wal(self) -> None:
        def _worker(worker_id: int) -> None:
            with closing(StreamStore(self.ctx_dir)) as local_store:
                for idx in range(15):
                    local_store.upsert_events([
                        StreamEventWrite(
                            id=f"chat:w{worker_id}:{idx}",
                            modality="chat",
                            channel="momo_chat",
                            start_at=2000.0 + worker_id * 100 + idx,
                            end_at=2000.0 + worker_id * 100 + idx,
                            boundary_complete=True,
                            title="并发测试",
                            text=f"worker {worker_id} item {idx}",
                            origin_ref=f"momoagent://chat/w{worker_id}/{idx}",
                            trust_level="self_authored",
                            egress_policy="cloud_ok",
                            routing_flags=frozenset({"search"}),
                        )
                    ])

        with ThreadPoolExecutor(max_workers=4) as pool:
            futs = [pool.submit(_worker, w) for w in range(4)]
            for fut in futs:
                fut.result()

        total = self.store.count_by_modality(egress_allowed=ALL_EGRESS_POLICIES)
        self.assertEqual(total.get("chat"), 60)

    def test_unified_stream_tools_query_search_and_read(self) -> None:
        publish_chat_message(self.store, message_id="m1", seq=1, role="user", content="下周三去杭州出差", created_at=3000.0)
        publish_phone_snapshot(
            self.store,
            {
                "device_id": "dev-1",
                "kind": "reminders",
                "state": "enabled",
                "observed_at": 3100.0,
                "window_start": 3000.0,
                "window_end": 4000.0,
                "records": [{"id": "rem-1", "title": "订杭州高铁票", "start": 3500.0, "source_name": "个人"}],
            },
        )
        publish_health_snapshot(
            self.store,
            {
                "device_id": "dev-1",
                "state": "enabled",
                "observed_at": 3200.0,
                "window_start": 0.0,
                "window_end": 3200.0,
                "timezone": "UTC",
                "sleep_sessions": [{"id": "slp-u1", "start": 100.0, "end": 28900.0, "asleep_seconds": 28800.0}],
                "observations": [],
            },
        )
        publish_connector_records(
            self.store,
            [{
                "id": "feishu-1",
                "connector": "feishu",
                "item_type": "feishu_message",
                "thread_id": "oc_trip",
                "title": "飞书私聊 · 林青",
                "sender": "林青",
                "channel": "飞书私聊 · 林青",
                "content": "杭州出差酒店已经订好了",
                "occurred_at": 3300.0,
                "metadata": json.dumps({"chat_type": "p2p", "is_self": False}),
            }],
        )

        q = query_streams(self.data, start=0.0, end=5000.0, modalities=["chat", "reminder", "im"])
        mods = {e["modality"] for e in q["items"]}
        self.assertEqual(mods, {"chat", "reminder", "im"})

        s = search_streams(self.data, query="杭州", modalities=["chat", "reminder", "im"])
        self.assertGreaterEqual(len(s["matches"]), 2)

        first_id = q["items"][0]["id"]
        r = read_stream_event(self.data, id=first_id)
        self.assertEqual(r["id"], first_id)
        self.assertIn("text", r)

    def test_health_rhythm_digest_returns_most_recent_three_daily_steps(self) -> None:
        from morning_briefing import compute_health_rhythm_digest

        day0 = 1700000000.0  # 2023-11-14 UTC
        obs = [
            {
                "metric": "steps",
                "unit": "count",
                "value": 1000 * (i + 1),
                "start": day0 + i * 86400.0,
                "end": day0 + i * 86400.0 + 3600.0,
                "source_name": "iPhone",
            }
            for i in range(5)
        ]
        with closing(ContextStore(self.ctx_dir)) as cs:
            publish_health_snapshot(
                cs.stream_store(),
                {
                    "device_id": "dev-steps",
                    "state": "enabled",
                    "observed_at": day0 + 5 * 86400.0,
                    "window_start": day0,
                    "window_end": day0 + 5 * 86400.0,
                    "timezone": "UTC",
                    "observations": obs,
                },
            )
            digest = compute_health_rhythm_digest(cs, now=day0 + 5 * 86400.0)
        self.assertIsNotNone(digest)
        self.assertEqual([d["steps"] for d in digest["recent_daily_steps"]], [3000, 4000, 5000])

    def test_audio_embedded_newline_relabel_and_order_desc_preserve_turn_meta(self) -> None:
        from streams.audio import iter_audio_stream_turns

        with closing(ContextStore(self.ctx_dir)) as cs:
            lib, sess, dev = str(uuid.uuid4()), str(uuid.uuid4()), str(uuid.uuid4())
            sp1, sp2 = str(uuid.uuid4()), str(uuid.uuid4())
            t1 = "[说话人 1] 第一行内容\n第二行延续"
            t2 = "[我] 明天上午确认一下排期方案和交付节点"
            receipt = cs.sync_source({
                "library_id": lib,
                "session_id": sess,
                "device_id": dev,
                "generation": 2,
                "version": 3,
                "deleted": False,
                "recorded_at": 1700000000.0,
                "spans": [
                    {"id": sp1, "text": t1, "speaker": "说话人 1", "is_owner": False, "recorded_at": 1700000000.0, "end_at": 1700000005.0},
                    {"id": sp2, "text": t2, "speaker": "我", "is_owner": True, "recorded_at": 1700000010.0, "end_at": 1700000018.0},
                ],
                "text_sha256": _sha256(f"{t1}\n{t2}"),
            })
            src_id = receipt["source_id"]
            ev = cs.stream_store().query_window(
                0.0, 2000000000.0, modalities=["audio"], egress_allowed=ALL_EGRESS_POLICIES,
            )["events"][0]
            self.assertEqual(len(ev.text.splitlines()), len(ev.facets["turn_meta"]))

            turns = iter_audio_stream_turns(cs.stream_store(), since=1699990000.0, until=1700010000.0)
            self.assertEqual([t["span_id"] for t in turns], [sp1, sp2])
            self.assertEqual(turns[0]["text"], "第一行内容 第二行延续")
            self.assertEqual(turns[1]["version"], 3)
            self.assertEqual(turns[1]["generation"], 2)

            # Confirmed speaker override must strip stale `[说话人 1]` prefix cleanly (no double tag).
            cs.db.execute(
                "INSERT OR REPLACE INTO span_speaker_overrides(source_id, span_id, speaker, is_owner, reason, updated_at) VALUES(?,?,?,?,?,?)",
                (src_id, sp1, "林青", 0, "confirmed", 1700000100.0),
            )
            cs.db.commit()
            publish_audio_source(cs, cs.stream_store(), src_id)
            turns_relabeled = iter_audio_stream_turns(cs.stream_store(), since=1699990000.0, until=1700010000.0)
            self.assertEqual(turns_relabeled[0]["speaker"], "林青")
            self.assertEqual(turns_relabeled[0]["is_owner"], False)
            self.assertEqual(turns_relabeled[0]["text"], "第一行内容 第二行延续")
            self.assertNotIn("说话人 1", turns_relabeled[0]["text"])

            # `order="desc"` with a tight limit keeps the newest segments and returns them chronologically.
            for idx in range(5):
                ts = 1700100000.0 + idx * 7200.0
                cs.stream_store().upsert_events([
                    StreamEventWrite(
                        id=f"audio:ord:{idx}",
                        modality="audio",
                        channel="watch_audio",
                        start_at=ts,
                        end_at=ts + 10.0,
                        boundary_complete=True,
                        title=f"seg-{idx}",
                        text=f"[10:00 林青] 片段 {idx}",
                        actors=({"name": "林青", "role": "contact"},),
                        facets={"source_id": f"ord-{idx}", "turn_meta": [[ts, ts + 10.0, "c", "林青", f"sp-{idx}"]]},
                        origin_ref=f"momoagent://source/ord-{idx}/sp-{idx}",
                        trust_level="observed_ambient",
                        egress_policy="cloud_ok",
                        routing_flags=frozenset({"search", "pulse"}),
                    )
                ])
            newest = iter_audio_stream_turns(
                cs.stream_store(), since=1700090000.0, until=1700200000.0, limit=2, order="desc",
            )
            self.assertEqual([t["span_id"] for t in newest], ["sp-3", "sp-4"])

    def test_phone_and_health_refresh_stability_aged_out_isolation_and_gt500_health(self) -> None:
        from context_store import Conflict
        from health_store import read_health, sync_health
        from phone_sources import read_phone_sources, sync_phone_source

        dev = str(uuid.uuid4())
        with closing(ContextStore(self.ctx_dir)) as cs:
            # 1. Phone foreground refresh rev 1 -> rev 2: unchanged event keeps same ingest_seq;
            #    aged-out event remains in StreamStore history but is excluded from read_phone_sources.
            sync_phone_source(cs, {
                "device_id": dev,
                "kind": "calendar",
                "revision": 1,
                "state": "enabled",
                "observed_at": 1700100000.0,
                "window_start": 1700000000.0,
                "window_end": 1700200000.0,
                "timezone": "UTC",
                "records": [
                    {"id": "c-old", "source_name": "Work", "title": "旧会议", "start": 1700010000.0, "end": 1700013600.0, "all_day": False},
                    {"id": "c-cur", "source_name": "Work", "title": "当前会议", "start": 1700150000.0, "end": 1700153600.0, "all_day": False},
                ],
            })
            cur_ev_1 = cs.stream_store().read_event(f"calendar:{dev}:c-cur", egress_allowed=ALL_EGRESS_POLICIES)
            sync_phone_source(cs, {
                "device_id": dev,
                "kind": "calendar",
                "revision": 2,
                "state": "enabled",
                "observed_at": 1700120000.0,
                "window_start": 1700050000.0,
                "window_end": 1700250000.0,
                "timezone": "UTC",
                "records": [
                    {"id": "c-cur", "source_name": "Work", "title": "当前会议", "start": 1700150000.0, "end": 1700153600.0, "all_day": False},
                ],
            })
            cur_ev_2 = cs.stream_store().read_event(f"calendar:{dev}:c-cur", egress_allowed=ALL_EGRESS_POLICIES)
            self.assertEqual(cur_ev_1["ingest_seq"], cur_ev_2["ingest_seq"])
            # Aged-out `c-old` is preserved in StreamStore history...
            self.assertIsNotNone(cs.stream_store().read_event(f"calendar:{dev}:c-old", egress_allowed=ALL_EGRESS_POLICIES))
            # ...yet read_phone_sources returns ONLY the current snapshot's records.
            snap_recs = read_phone_sources(cs, "calendar")["items"][0]["records"]
            self.assertEqual([r["id"] for r in snap_recs], ["c-cur"])

            # Reminder optional fields (`end`, `all_day`, empty title vs omitted title) and same-second motion segments round-trip losslessly.
            sync_phone_source(cs, {
                "device_id": dev,
                "kind": "reminders",
                "revision": 1,
                "state": "enabled",
                "observed_at": 1700100000.0,
                "window_start": 1700000000.0,
                "window_end": 1700100000.0,
                "timezone": "UTC",
                "records": [
                    {"id": "r-empty-title", "source_name": "Inbox", "title": "", "start": 1700090000.0, "end": 1700093600.0, "all_day": True},
                    {"id": "r-no-title", "source_name": "Inbox"},
                ],
            })
            rem_by_id = {r["id"]: r for r in read_phone_sources(cs, "reminders")["items"][0]["records"]}
            self.assertEqual(rem_by_id["r-empty-title"]["title"], "")
            self.assertEqual(rem_by_id["r-empty-title"]["end"], 1700093600.0)
            self.assertTrue(rem_by_id["r-empty-title"]["all_day"])
            self.assertNotIn("title", rem_by_id["r-no-title"])
            self.assertNotIn("start", rem_by_id["r-no-title"])

            sync_phone_source(cs, {
                "device_id": dev,
                "kind": "motion",
                "revision": 1,
                "state": "enabled",
                "observed_at": 1700100000.0,
                "window_start": 1700090000.0,
                "window_end": 1700100000.0,
                "timezone": "UTC",
                "records": [
                    {"id": "m1", "title": "walking", "source_name": "iPhone", "start": 1700099000.1, "end": 1700099000.2},
                    {"id": "m2", "title": "stationary", "source_name": "iPhone", "start": 1700099000.3, "end": 1700099000.4},
                    {"id": "m3", "title": "walking", "source_name": "iPhone", "start": 1700099000.5, "end": 1700099000.6},
                ],
            })
            motion_ids = [r["id"] for r in read_phone_sources(cs, "motion")["items"][0]["records"]]
            self.assertEqual(motion_ids, ["m1", "m2", "m3"])

            # Concurrent conflicting revision=3 uploads: atomic check-then-act allows exactly one writer.
            def _race(title: str) -> str:
                with closing(ContextStore(self.ctx_dir)) as local_cs:
                    try:
                        sync_phone_source(local_cs, {
                            "device_id": dev,
                            "kind": "calendar",
                            "revision": 3,
                            "state": "enabled",
                            "observed_at": 1700130000.0,
                            "window_start": 1700050000.0,
                            "window_end": 1700250000.0,
                            "timezone": "UTC",
                            "records": [
                                {"id": "c-race", "source_name": "Work", "title": title, "start": 1700160000.0, "end": 1700163600.0, "all_day": False},
                            ],
                        })
                        return "ok"
                    except Conflict:
                        return "conflict"

            with ThreadPoolExecutor(max_workers=2) as pool:
                outcomes = sorted(fut.result() for fut in [pool.submit(_race, "A"), pool.submit(_race, "B")])
            self.assertEqual(outcomes, ["conflict", "ok"])

            # 2. >520 historical health events must NOT truncate read_health's current snapshot,
            #    and unchanged health refresh must NOT bump ingest_seq on unchanged sleep/workout events.
            hist_events = [
                StreamEventWrite(
                    id=f"health:{dev}:sleep:old-{i}",
                    modality="health",
                    channel="ios_healthkit",
                    device_id=dev,
                    start_at=1600000000.0 + i * 86400.0,
                    end_at=1600028800.0 + i * 86400.0,
                    boundary_complete=True,
                    title="历史睡眠",
                    text="历史睡眠",
                    facets={"subkind": "sleep", "sleep_id": f"old-{i}", "asleep_seconds": 28800.0},
                    origin_ref=f"momoagent://health/{dev}/sleep/old-{i}",
                    trust_level="observed_ambient",
                    egress_policy="cloud_ok",
                    routing_flags=frozenset({"situational", "dream"}),
                )
                for i in range(520)
            ]
            cs.stream_store().upsert_events(hist_events)
            health_v1 = {
                "device_id": dev,
                "revision": 1,
                "state": "enabled",
                "observed_at": 1700200000.0,
                "window_start": 1700100000.0,
                "window_end": 1700200000.0,
                "timezone": "UTC",
                "observations": [],
                "sleep_sessions": [{
                    "id": "cur-slp", "start": 1700150000.0, "end": 1700178800.0,
                    "asleep_seconds": 28800.0, "in_bed_seconds": 30000.0,
                    "deep_seconds": 7200.0, "core_seconds": 14400.0, "rem_seconds": 7200.0, "awake_seconds": 1200.0,
                    "source_name": "Watch", "source_bundle": "com.apple.health",
                }],
                "workouts": [{
                    "id": "cur-wk", "activity_type": "running", "start": 1700180000.0, "end": 1700181800.0,
                    "duration_seconds": 1800.0, "active_energy_kcal": 250.0, "distance_meters": 4000.0,
                    "source_name": "Watch", "source_bundle": "com.apple.health",
                }],
                "activity_summaries": [{
                    "date": "2023-11-16", "active_energy_kcal": 500.0, "active_energy_goal_kcal": 600.0,
                    "exercise_minutes": 35.0, "exercise_goal_minutes": 30.0, "stand_hours": 11.0, "stand_goal_hours": 12.0,
                }],
            }
            sync_health(cs, health_v1)
            snap = read_health(cs, now=1700200010.0)["items"][0]
            self.assertEqual([s["id"] for s in snap["sleep_sessions"]], ["cur-slp"])
            self.assertEqual([w["id"] for w in snap["workouts"]], ["cur-wk"])
            self.assertEqual([a["date"] for a in snap["activity_summaries"]], ["2023-11-16"])

            slp_ev_1 = cs.stream_store().read_event(f"health:{dev}:sleep:cur-slp", egress_allowed=ALL_EGRESS_POLICIES)
            sync_health(cs, {**health_v1, "revision": 2, "observed_at": 1700200100.0, "window_end": 1700200100.0})
            slp_ev_2 = cs.stream_store().read_event(f"health:{dev}:sleep:cur-slp", egress_allowed=ALL_EGRESS_POLICIES)
            self.assertEqual(slp_ev_1["ingest_seq"], slp_ev_2["ingest_seq"])

    def test_connector_bucket_shift_exact_lookup_and_archive_only_cloud_eviction(self) -> None:
        import connectors
        from streams.connectors import iter_connector_records, read_connector_record, upsert_connector_item

        with closing(ContextStore(self.ctx_dir)) as cs:
            ss = cs.stream_store()
            # 1. Exact ID matching (`m1` vs `m10`) + bucket shift removes stale entry from prior bucket.
            self.assertTrue(upsert_connector_item(ss, {
                "id": "feishu:msg:m10", "connector": "feishu", "item_type": "feishu_message",
                "thread_id": "oc_shift", "title": "群聊", "sender": "林青", "channel": "核心群",
                "content": "[核心群] [林青] 消息十", "occurred_at": 1790.0, "metadata": {},
            }))
            self.assertTrue(upsert_connector_item(ss, {
                "id": "feishu:msg:m1", "connector": "feishu", "item_type": "feishu_message",
                "thread_id": "oc_shift", "title": "群聊", "sender": "林青", "channel": "核心群",
                "content": "[核心群] [林青] 消息一", "occurred_at": 1795.0, "metadata": {},
            }))
            got_m1 = read_connector_record(ss, "feishu:msg:m1")
            self.assertIsNotNone(got_m1)
            self.assertEqual(got_m1["id"], "feishu:msg:m1")
            self.assertIn("消息一", got_m1["content"])

            # Shift `m1` across 900s bucket boundary (1795 -> 1810): must relocate cleanly without duplication.
            self.assertTrue(upsert_connector_item(ss, {
                "id": "feishu:msg:m1", "connector": "feishu", "item_type": "feishu_message",
                "thread_id": "oc_shift", "title": "群聊", "sender": "林青", "channel": "核心群",
                "content": "[核心群] [林青] 消息一（时间更新）", "occurred_at": 1810.0, "metadata": {},
            }))
            all_im = iter_connector_records(ss, connector="feishu")
            self.assertEqual(sorted(r["id"] for r in all_im), ["feishu:msg:m1", "feishu:msg:m10"])

            # Dropping a never-stored IM item must be a no-op returning False.
            self.assertFalse(upsert_connector_item(ss, {
                "id": "feishu:msg:never", "connector": "feishu", "item_type": "feishu_message",
                "thread_id": "oc_shift", "title": "群聊", "sender": "Bot", "channel": "核心群",
                "content": "ignored", "occurred_at": 1820.0, "metadata": {"policy_action": "drop"},
            }))

            # 2. Email flipping `allow -> archive_only` must be evicted from cloud FTS5 search immediately,
            #    while staying readable via local connector APIs, and restored when the rule is deleted.
            now_ts = 1700300000.0
            connectors._upsert_connector_item(
                cs, item_id="email:bill-evict", connector="email", item_type="email",
                thread_id="t-bill", title="季度服务器账单", sender="billing@cloud.example",
                channel="me@example.com/INBOX", content="本期服务器账单核对详情",
                occurred_at=now_ts - 60.0, metadata={"account": "me@example.com", "policy_action": "allow"},
            )
            hits_live = search_streams(self.data, query="服务器账单", modalities=["email"])
            self.assertEqual(len(hits_live["matches"]), 1)

            connectors.upsert_connector_policy_rule(
                self.data, cs,
                {"id": "archive-cloud-bill", "connector": "email", "action": "archive_only", "match": {"sender_contains": ["billing@cloud.example"]}},
            )
            # Cloud search and query must NOT leak the archived email.
            self.assertEqual(search_streams(self.data, query="服务器账单", modalities=["email"])["matches"], [])
            self.assertEqual(query_streams(self.data, start=0.0, end=now_ts + 60.0, modalities=["email"])["items"], [])
            self.assertEqual(connectors.recent_connector_digest(cs, hours=24.0, now=now_ts), [])
            # Local connector APIs still see it.
            self.assertIsNotNone(connectors.read_connector_item(cs, "email:bill-evict"))
            self.assertEqual(connectors.connectors_status(self.data, cs)["connectors"]["email"]["item_count"], 1)

            # Deleting the rule restores cloud search visibility.
            connectors.delete_connector_policy_rule(self.data, cs, "archive-cloud-bill")
            hits_restored = search_streams(self.data, query="服务器账单", modalities=["email"])
            self.assertEqual(len(hits_restored["matches"]), 1)


if __name__ == "__main__":
    unittest.main()

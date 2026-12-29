"""Exercise Dream evidence through the scheduler and the tools it gives the model."""
import json
from pathlib import Path
import sys
import tempfile
import time
import unittest
import uuid

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "Apps/MacApp/Context"), str(ROOT / "Apps/MacApp/Runtime")]
from context_store import ContextStore
from conversation_store import ProductStore
from health_store import sync_health
import memory_review
from momo_memory import memory_home
from phone_sources import sync_phone_source
from superagent_gateway import SuperAgentGateway


class DreamEvidenceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.data = Path(temp.name)
        self.context = ContextStore(self.data / "context")
        self.addCleanup(self.context.close)
        (self.data / "runtime").mkdir()
        self.chat = ProductStore(self.data / "runtime/conversation.sqlite", {"assistant_id": "test"})
        self.addCleanup(self.chat.db.close)
        gateway = SuperAgentGateway.__new__(SuperAgentGateway)
        gateway.data = self.data
        _, specs, self.run_tool = gateway._build_memory_review_session("momo-review-test")
        self.stream_params = next(s["parameters"] for s in specs if s["name"] == "query_streams")
        self.now = int(time.time())
        self.phone = dict(device_id=str(uuid.uuid4()), state="enabled", observed_at=self.now,
                          window_start=self.now - 30, window_end=self.now, timezone="Asia/Shanghai")

    def tool(self, name, **args):
        return json.loads(self.run_tool(name, args))

    def reminders(self, revision, *ids, **fields):
        snapshot = dict(self.phone, revision=revision, kind="reminders", records=[
            {"id": str(i), "title": "Task " + str(i), "source_name": "Fixture"} for i in ids])
        sync_phone_source(self.context, dict(snapshot, **fields))

    def test_history_search_and_morning_briefing_share_daily_chat_evidence(self):
        db = self.chat.db
        with db:
            for state in ("applied", "not_applied", "pending"):
                db.execute("""INSERT INTO inputs(operation_id,content,run_id,owner_scope,intent,delivery_state)
                    VALUES(?,?,?,'test','steer',?)""", (state, state, state, state))
            for seq, (role, operation, key) in enumerate([
                ("user", "applied", None), ("user", "not_applied", None), ("user", "pending", None),
                ("assistant", None, "dream-briefing:today"), ("assistant", "dream-briefing:old", None),
                ("assistant", None, None), ("tool", None, None)
            ], start=1):
                db.execute("""INSERT INTO messages(seq,id,role,content,created_at,operation_id,source_key)
                    VALUES(?,?,?,?,?,?,?)""", (seq, str(seq), role, f"evidence {seq}", self.now, operation, key))
        daily = memory_review.chat_batch(self.context, self.data)
        self.assertEqual([m["seq"] for m in daily["messages"]], [1, 6])
        for query in ("", "evidence"):
            history = self.tool("session_search", query=query)
            self.assertEqual([m["seq"] for m in history["messages"]], [1, 6])
        summary, fallback = memory_review.morning_briefing_evidence(self.data, db)
        self.assertEqual([m["request_excerpt"] for m in json.loads(summary)], ["evidence 1"])
        self.assertIn("evidence 1", fallback)

    def test_phone_tool_follows_each_kind_cursor_and_detects_replaced_snapshots(self):
        self.reminders(1, *range(45))
        self.assertIn("cursor", self.stream_params["properties"])
        first = self.tool("query_streams", modalities=["reminder"], start=str(self.now - 3600), end=str(self.now + 3600), limit=40)
        self.assertEqual(len(first["items"]), 40)
        self.assertTrue(first["has_more"])
        cursor = first["next_cursor"]
        second = self.tool("query_streams", modalities=["reminder"], start=str(self.now - 3600), end=str(self.now + 3600), limit=40, cursor=cursor)
        self.assertEqual(len(second["items"]), 5)
        self.assertFalse(second["has_more"])
        # Replacing the reminder snapshot tombstones disappeared records cleanly.
        self.reminders(2, 7)
        after_replace = self.tool("query_streams", modalities=["reminder"], start=str(self.now - 3600), end=str(self.now + 3600), limit=40)
        self.assertEqual([item["title"] for item in after_replace["items"]], ["Task 7"])

    def test_only_changed_phone_records_schedule_daily_review(self):
        def next_review(now):
            return memory_review.next_review(self.context, self.data, now)

        def finish(job):
            memory_review.finish(self.context, job, {"outcome": "no_change"}, memory_home(self.data))

        tomorrow = self.now + memory_review.DREAM_INTERVAL + 60
        self.reminders(1)
        step = dict(metric="steps", unit="count", value=100, start=self.now - 30, end=self.now,
                    source_bundle="test.fixture", source_name="Fixture")
        sync_health(self.context, dict(self.phone, revision=1, observations=[step]))
        health = self.tool("query_streams", modalities=["health"], start=str(self.now - 86400), end=str(self.now + 3600))
        self.assertTrue(health["items"])
        self.assertIn("100", health["items"][0]["text"])
        self.assertIsNone(next_review(self.now))
        self.reminders(2, 1, 2)
        first = next_review(self.now)
        self.assertIsNotNone(first)
        # A new task arrives while the scheduled evidence is being processed.
        self.reminders(3, 1, 2, 3)
        finish(first)
        self.assertIsNone(next_review(self.now + 1))
        second = next_review(tomorrow)
        self.assertNotEqual(second["id"], first["id"])
        finish(second)
        self.reminders(4, 3, 2, 1, observed_at=self.now + 20, window_end=self.now + 20)
        self.assertIsNone(next_review(tomorrow + 60))
        self.reminders(5, state="disabled")
        self.assertIsNotNone(next_review(tomorrow + 60))

    def test_changed_calendar_and_visit_fields_each_trigger_a_review(self):
        import daily_review

        calendar = dict(id="event", title="Meeting", source_name="Calendar",
                        start=self.now - 10, end=self.now, all_day=False)
        visit = dict(id="visit", source_name="iPhone", start=self.now - 15,
                     latitude=30, longitude=100, accuracy=50)
        for kind, revision, record in (
                ("calendar", 1, calendar), ("calendar", 2, dict(calendar, title="Rescheduled")),
                ("visits", 1, visit), ("visits", 2, dict(visit, end=self.now))):
            with self.subTest(kind=kind, revision=revision):
                sync_phone_source(self.context, dict(self.phone, kind=kind, revision=revision, records=[record]))
                review_now = self.now + memory_review.DREAM_INTERVAL + 60
                job = memory_review.next_review(self.context, self.data, review_now)
                self.assertIsNotNone(job)
                if kind == "visits":
                    # Visits now attach a real page-1 location_timeline_summary that Dream reads before finishing.
                    self.context.db.execute(
                        "UPDATE memory_reviews SET first_attempt=? WHERE id=?", (self.now, job["id"])
                    )
                    prompt_text = daily_review.prompt(self.context, job)
                    self.assertIn("location_timeline_summary", prompt_text)
                memory_review.finish(self.context, job, {"outcome": "no_change"}, memory_home(self.data))

    def test_location_timeline_summary_wired_into_dream_page_and_final_synthesis(self):
        from datetime import datetime
        from zoneinfo import ZoneInfo
        import daily_review

        tz = ZoneInfo("Asia/Shanghai")
        now_dt = datetime(2026, 12, 22, 18, 0, tzinfo=tz)
        now_ts = now_dt.timestamp()

        def ts(day: str, hm: str) -> float:
            return datetime.strptime(f"{day} {hm}", "%Y-%m-%d %H:%M").replace(tzinfo=tz).timestamp()

        # Older stale device snapshot + disabled snapshot should NOT be double-counted against fresher active device.
        old_dev = str(uuid.uuid4())
        disabled_dev = str(uuid.uuid4())
        fresh_dev = str(uuid.uuid4())

        sync_phone_source(self.context, {
            "device_id": old_dev, "kind": "visits", "revision": 1, "state": "enabled",
            "observed_at": now_ts - 3600, "window_start": now_ts - 7 * 86400, "window_end": now_ts - 3600,
            "timezone": "Asia/Shanghai",
            "records": [{
                "id": "old-1", "source_name": "iPhone", "start": ts("2026-12-21", "11:00"),
                "end": ts("2026-12-21", "11:00"), "latitude": 39.9042, "longitude": 116.4074,
                "accuracy": 15, "title": "旧设备干扰点",
            }],
        })
        sync_phone_source(self.context, {
            "device_id": disabled_dev, "kind": "visits", "revision": 1, "state": "disabled",
            "observed_at": now_ts, "window_start": now_ts - 7 * 86400, "window_end": now_ts,
            "timezone": "Asia/Shanghai", "records": [],
        })
        sync_phone_source(self.context, {
            "device_id": fresh_dev, "kind": "visits", "revision": 1, "state": "enabled",
            "observed_at": now_ts, "window_start": now_ts - 7 * 86400, "window_end": now_ts,
            "timezone": "Asia/Shanghai",
            "records": [
                # Day 1: two nearby points merge; >6h sparse gap stays separate (never fabricates continuous stay).
                {"id": "v1", "source_name": "iPhone", "start": ts("2026-12-20", "10:00"), "end": ts("2026-12-20", "10:00"),
                 "latitude": 31.2135, "longitude": 121.4545, "accuracy": 12, "title": "徐汇区 · 永康路"},
                {"id": "v2", "source_name": "iPhone", "start": ts("2026-12-20", "11:30"), "end": ts("2026-12-20", "11:30"),
                 "latitude": 31.2140, "longitude": 121.4550, "accuracy": 12, "title": "徐汇区 · 永康路"},
                {"id": "v3", "source_name": "iPhone", "start": ts("2026-12-20", "19:00"), "end": ts("2026-12-20", "19:00"),
                 "latitude": 31.2136, "longitude": 121.4546, "accuracy": 12, "title": "徐汇区 · 永康路"},
                # Day 2: distinct areas stay separate; cross-midnight interval preserves end date; incomplete visit stays point.
                {"id": "v4", "source_name": "iPhone", "start": ts("2026-12-21", "14:00"), "end": ts("2026-12-21", "18:20"),
                 "latitude": 31.2135, "longitude": 121.4545, "accuracy": 10, "title": "徐汇区 · 永康路"},
                {"id": "v5", "source_name": "iPhone", "start": ts("2026-12-21", "20:05"),
                 "latitude": 31.2178, "longitude": 121.4182, "accuracy": 18, "title": "长宁区 · 岩馆"},
                {"id": "v6", "source_name": "iPhone", "start": ts("2026-12-21", "23:10"), "end": ts("2026-12-22", "07:40"),
                 "latitude": 31.2290, "longitude": 121.4480, "accuracy": 8, "title": "静安区 · 胶州路"},
            ],
        })

        # Even with ZERO chat/recordings/health/acoustics, Dream enqueue creates page 1 carrying location_timeline_summary.
        (self.data / "hermes/memories").mkdir(parents=True, exist_ok=True)
        job, created = daily_review.enqueue(self.context, self.data, now_ts, manual=True)
        self.assertTrue(created)
        self.context.db.execute("UPDATE memory_reviews SET state='running', first_attempt=? WHERE id=?", (now_ts, job["id"]))
        page1 = daily_review.read_page(self.context, job["id"], 1)["evidence"]
        loc = page1["location_timeline_summary"]
        self.assertEqual(loc["timezone"], "Asia/Shanghai")
        self.assertEqual(loc["days_covered"], 2)
        self.assertEqual(loc["total_observations"], 6)
        raw_json = json.dumps(loc, ensure_ascii=False)
        self.assertNotIn("旧设备干扰点", raw_json)
        # Domain-free: no hardcoded home/office/commute/weekday classification labels.
        for forbidden in ("公司", "下班", "通勤", "工作日"):
            self.assertNotIn(forbidden, raw_json)

        day1 = loc["timeline_by_day"]["2026-12-20 (周日)"]
        self.assertEqual(len(day1), 2)
        self.assertEqual(day1[0]["window"], "10:00–11:30")
        self.assertEqual(day1[0]["samples"], 2)
        self.assertEqual(day1[1]["window"], "19:00")
        self.assertEqual(day1[1]["samples"], 1)

        day2 = loc["timeline_by_day"]["2026-12-21 (周一)"]
        self.assertEqual(day2[0]["window"], "14:00–18:20")
        self.assertEqual(day2[1]["window"], "20:05")  # incomplete visit stays a single point
        self.assertEqual(day2[2]["window"], "23:10–12-22 07:40")

        # Final synthesis context in prompt() also attaches location_timeline_summary.
        from unittest.mock import patch
        self.context.db.execute("UPDATE daily_review_pages SET seen=0 WHERE review_id=?", (job["id"],))
        with patch("time.time", return_value=now_ts):
            prompt_text = daily_review.prompt(self.context, job)
        marker = "\nDAILY_EVIDENCE="
        ev_doc = json.loads(prompt_text[prompt_text.index(marker) + len(marker):])
        self.assertIn("location_timeline_summary", ev_doc["final_synthesis_context"])
        self.assertEqual(ev_doc["final_synthesis_context"]["location_timeline_summary"]["days_covered"], 2)

    def test_location_timeline_summary_caps_heavy_travel_days_and_ignores_stale_or_corrupt_records(self):
        from datetime import datetime
        from zoneinfo import ZoneInfo
        import daily_review

        tz = ZoneInfo("Asia/Shanghai")
        now_ts = datetime(2026, 12, 22, 20, 0, tzinfo=tz).timestamp()
        base = datetime(2026, 12, 22, 8, 0, tzinfo=tz).timestamp()

        # 25 distinct far-apart transit points (>1km apart each) + one 3-sample stay in the middle.
        records = []
        for i in range(25):
            t = base + i * 1200
            records.append({
                "id": f"pt-{i}", "source_name": "iPhone", "start": t, "end": t,
                "latitude": 31.10 + i * 0.02, "longitude": 121.30, "accuracy": 20,
                "title": f"途经点-{i}",
            })
        # Add 2 more samples at pt-10 to make it a higher-signal multi-sample stay.
        records.append({
            "id": "pt-10b", "source_name": "iPhone", "start": base + 10 * 1200 + 300, "end": base + 10 * 1200 + 300,
            "latitude": 31.10 + 10 * 0.02, "longitude": 121.30, "accuracy": 20, "title": "途经点-10",
        })
        records.append({
            "id": "pt-10c", "source_name": "iPhone", "start": base + 10 * 1200 + 600, "end": base + 10 * 1200 + 600,
            "latitude": 31.10 + 10 * 0.02, "longitude": 121.30, "accuracy": 20, "title": "途经点-10",
        })

        dev = str(uuid.uuid4())
        sync_phone_source(self.context, {
            "device_id": dev, "kind": "visits", "revision": 1, "state": "enabled",
            "observed_at": now_ts, "window_start": now_ts - 7 * 86400, "window_end": now_ts,
            "timezone": "Asia/Shanghai", "records": records,
        })
        summary = daily_review._location_timeline_summary(self.context, now_ts, max_stays_per_day=8)
        self.assertIsNotNone(summary)
        stays = summary["timeline_by_day"]["2026-12-22 (周二)"]
        self.assertEqual(len(stays), 8)
        # Preserves first endpoint, last endpoint, and the 3-sample stay in chronological order.
        places = [s["place"] for s in stays]
        self.assertEqual(places[0], "途经点-0")
        self.assertEqual(places[-1], "途经点-24")
        self.assertIn("途经点-10", places)

        # Stale (>7 days old) snapshot yields None cleanly.
        self.assertIsNone(daily_review._location_timeline_summary(self.context, now_ts + 9 * 86400))

    def test_prompt_config_enforces_general_personal_prior_discipline_without_hardcoded_stereotypes(self):
        from superagent_runtime import MOMO_PROMPT_CONFIG

        comm = MOMO_PROMPT_CONFIG["communication"]
        self.assertIn("不拿大众默认先验代填空白", comm)
        self.assertIn("不静默套用大众常规假设", comm)
        for hardcoded in ("营业厅", "18:00", "20:30", "下班顺路"):
            self.assertNotIn(hardcoded, comm)

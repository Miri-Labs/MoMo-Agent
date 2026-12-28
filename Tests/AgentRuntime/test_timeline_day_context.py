import json
from pathlib import Path
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
import uuid

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "Apps/MacApp/Context"), str(ROOT / "Apps/MacApp/Access")]

from context_server import ContextService  # noqa: E402
from context_store import ContextStore  # noqa: E402
import health_store  # noqa: E402
from rtc_transport import permitted_route  # noqa: E402
import timeline_day_context as day_ctx  # noqa: E402


class TimelineDayContextTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.directory = Path(self.tmp.name)
        self.store = ContextStore(self.directory)
        self.addCleanup(self.store.close)
        self.device_id = str(uuid.uuid4())

    def sample_item(
        self,
        day_key: str = "2026-12-20",
        *,
        is_finalized: bool = False,
        updated_at: float = 1797931200.0,
        high_c: int = 5,
        low_c: int = 1,
        total_minutes: int = 15,
        workouts: list | None = None,
    ) -> dict:
        workout_list = workouts if workouts is not None else []
        return {
            "day_key": day_key,
            "weather": {
                "condition_code": "snow",
                "symbol_name": "cloud.snow.fill",
                "high_celsius": high_c,
                "low_celsius": low_c,
            },
            "sun": {
                "sunrise": 1797893280.0,
                "sunset": 1797929760.0,
                "timezone_offset_seconds": 28800,
                "source": "weatherkit",
            },
            "exercise": {
                "total_minutes": total_minutes,
                "workout_count": len(workout_list),
                "workouts": workout_list,
            },
            "is_finalized": is_finalized,
            "updated_at": updated_at,
        }

    def test_sync_and_read_round_trip_with_monotonic_finalized_guard(self) -> None:
        first = day_ctx.sync_timeline_day_contexts(
            self.store,
            {
                "device_id": self.device_id,
                "items": [self.sample_item("2026-12-20", is_finalized=True, updated_at=1000.0, high_c=5)],
            },
        )
        self.assertEqual(first["stored"], 1)

        # Non-finalized overwrite of a finalized day is skipped.
        downgrade = day_ctx.sync_timeline_day_contexts(
            self.store,
            {
                "device_id": self.device_id,
                "items": [self.sample_item("2026-12-20", is_finalized=False, updated_at=2000.0, high_c=9)],
            },
        )
        self.assertEqual(downgrade["stored"], 0)

        # Older finalized payload is also skipped.
        older = day_ctx.sync_timeline_day_contexts(
            self.store,
            {
                "device_id": self.device_id,
                "items": [self.sample_item("2026-12-20", is_finalized=True, updated_at=900.0, high_c=8)],
            },
        )
        self.assertEqual(older["stored"], 0)

        result = day_ctx.read_timeline_day_contexts(self.store)
        self.assertEqual(len(result["items"]), 1)
        self.assertEqual(result["items"][0]["weather"]["high_celsius"], 5)
        self.assertTrue(result["items"][0]["is_finalized"])

        # Newer finalized correction succeeds.
        upgraded = day_ctx.sync_timeline_day_contexts(
            self.store,
            {
                "device_id": self.device_id,
                "items": [self.sample_item("2026-12-20", is_finalized=True, updated_at=3000.0, high_c=6)],
            },
        )
        self.assertEqual(upgraded["stored"], 1)
        after = day_ctx.read_timeline_day_contexts(self.store)
        self.assertEqual(after["items"][0]["weather"]["high_celsius"], 6)

    def test_validation_rejects_malformed_payloads(self) -> None:
        bad_cases = [
            {"device_id": self.device_id, "items": "not-a-list"},
            {"device_id": 12345, "items": []},
            {"device_id": None, "items": []},
            {"device_id": "not-a-uuid", "items": []},
            {"device_id": self.device_id, "items": [{"day_key": "2026/12/20", "updated_at": 1000.0, "is_finalized": False}]},
            {"device_id": self.device_id, "items": [self.sample_item("2026-12-20", high_c=1, low_c=5)]},
            {"device_id": self.device_id, "items": [self.sample_item("2026-12-20", high_c=150, low_c=1)]},
            {
                "device_id": self.device_id,
                "items": [
                    {
                        "day_key": "2026-12-20",
                        "updated_at": 1000.0,
                        "is_finalized": False,
                        "sun": {"sunset": 1797929760.0, "source": "unknown_api"},
                    }
                ],
            },
            {
                "device_id": self.device_id,
                "items": [
                    {
                        "day_key": "2026-12-20",
                        "updated_at": 1000.0,
                        "is_finalized": False,
                        "exercise": {"total_minutes": -5, "workout_count": 0, "workouts": []},
                    }
                ],
            },
            {
                "device_id": self.device_id,
                "items": [
                    {
                        "day_key": "2026-12-20",
                        "updated_at": 1000.0,
                        "is_finalized": False,
                        "exercise": {"total_minutes": 20, "workout_count": 1, "workouts": "not-a-list"},
                    }
                ],
            },
            {
                "device_id": self.device_id,
                "items": [
                    {
                        "day_key": "2026-12-20",
                        "updated_at": 1000.0,
                        "is_finalized": False,
                        "exercise": {
                            "total_minutes": 20,
                            "workout_count": 1,
                            "workouts": [{"start_at": 1797935400.0, "duration_minutes": 0, "activity_type": "running"}],
                        },
                    }
                ],
            },
            {
                "device_id": self.device_id,
                "items": [
                    {
                        "day_key": "2026-12-20",
                        "updated_at": 1000.0,
                        "is_finalized": False,
                        "exercise": {
                            "total_minutes": 20,
                            "workout_count": 1,
                            "workouts": [{"start_at": -1.0, "duration_minutes": 30, "activity_type": "running"}],
                        },
                    }
                ],
            },
            {
                "device_id": self.device_id,
                "items": [
                    {
                        "day_key": "2026-12-20",
                        "updated_at": 1000.0,
                        "is_finalized": False,
                        "exercise": {
                            "total_minutes": 20,
                            "workout_count": 1,
                            "workouts": [{"start_at": 1797935400.0, "duration_minutes": 30, "activity_type": "   "}],
                        },
                    }
                ],
            },
            {
                "device_id": self.device_id,
                "items": [
                    {
                        "day_key": "2026-12-20",
                        "updated_at": 1000.0,
                        "is_finalized": False,
                        "exercise": {
                            "total_minutes": 20,
                            "workout_count": 21,
                            "workouts": [
                                {"start_at": 1797935400.0 + i * 60, "duration_minutes": 5, "activity_type": "running"}
                                for i in range(21)
                            ],
                        },
                    }
                ],
            },
            {
                "device_id": self.device_id,
                "items": [
                    self.sample_item("2026-12-20"),
                    self.sample_item("2026-12-20"),
                ],
            },
        ]
        for payload in bad_cases:
            with self.assertRaises(ValueError, msg=f"Expected ValueError for {payload}"):
                day_ctx.sync_timeline_day_contexts(self.store, payload)

    def test_timed_workouts_round_trip_sorted_and_preserved_without_ring_minutes(self) -> None:
        item = self.sample_item(
            "2026-12-20",
            total_minutes=0,
            workouts=[
                {
                    "start_at": 1797935400.0,
                    "duration_minutes": 40,
                    "activity_type": "running",
                    "timezone_offset_seconds": 28800,
                },
                {
                    "start_at": 1797895200.0,
                    "duration_minutes": 30,
                    "activity_type": "traditional_strength_training",
                    "timezone_offset_seconds": 28800,
                },
            ],
        )
        res = day_ctx.sync_timeline_day_contexts(
            self.store,
            {"device_id": self.device_id, "items": [item]},
        )
        self.assertEqual(res["stored"], 1)
        stored = day_ctx.read_timeline_day_contexts(self.store)["items"][0]
        workouts = stored["exercise"]["workouts"]
        self.assertEqual(len(workouts), 2)
        self.assertEqual(workouts[0]["activity_type"], "traditional_strength_training")
        self.assertEqual(workouts[0]["duration_minutes"], 30)
        self.assertEqual(workouts[1]["activity_type"], "running")
        self.assertEqual(workouts[1]["duration_minutes"], 40)

        # Stored rows missing `workouts` (e.g. pre-existing dev DB) normalize to [] on read.
        with self.store.write():
            legacy_doc = json.dumps({
                "day_key": "2026-12-18",
                "weather": None,
                "sun": None,
                "exercise": {"total_minutes": 15, "workout_count": 0},
                "is_finalized": False,
                "updated_at": 1797800000.0,
            })
            self.store.db.execute(
                "INSERT OR REPLACE INTO timeline_day_contexts(day_key, device_id, payload, updated_at, is_finalized) VALUES (?,?,?,?,?)",
                ("2026-12-18", self.device_id, legacy_doc, 1797800000.0, 0),
            )
        listed = {d["day_key"]: d for d in day_ctx.read_timeline_day_contexts(self.store)["items"]}
        self.assertEqual(listed["2026-12-18"]["exercise"]["workouts"], [])

    def test_limit_ordering_and_zero_exercise_omission(self) -> None:
        items = [
            self.sample_item(f"2026-12-0{idx}", updated_at=float(1000 + idx), total_minutes=0 if idx == 9 else idx * 5)
            for idx in range(1, 10)
        ]
        day_ctx.sync_timeline_day_contexts(self.store, {"device_id": self.device_id, "items": items})

        listed = day_ctx.read_timeline_day_contexts(self.store, limit=3)
        self.assertEqual([d["day_key"] for d in listed["items"]], ["2026-12-09", "2026-12-08", "2026-12-07"])
        self.assertIsNone(listed["items"][0]["exercise"])
        self.assertEqual(listed["items"][1]["exercise"]["total_minutes"], 40)

    def test_http_endpoints_round_trip(self) -> None:
        (self.directory / "api-key").write_text("test-pairing-key")
        service = ContextService(
            self.directory,
            dict(
                data_url="http://127.0.0.1:0",
                base_url="http://127.0.0.1:1",
                workspace_id=str(uuid.uuid4()),
                assistant_id=str(uuid.uuid4()),
            ),
        )
        thread = threading.Thread(target=service.server.serve_forever, daemon=True)
        thread.start()
        def _cleanup_service() -> None:
            service.server.shutdown()
            service.server.server_close()
            thread.join(timeout=5)
        self.addCleanup(_cleanup_service)
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        port = service.server.server_address[1]
        base = f"http://127.0.0.1:{port}"
        headers = {
            "Content-Type": "application/json",
            "Authorization": "Bearer test-pairing-key",
        }

        req = urllib.request.Request(
            f"{base}/v1/timeline-day-context",
            data=json.dumps({
                "device_id": self.device_id,
                "items": [self.sample_item("2026-12-20", is_finalized=True)],
            }).encode(),
            headers=headers,
            method="POST",
        )
        with opener.open(req) as resp:
            self.assertEqual(resp.status, 200)
            body = json.loads(resp.read().decode())
            self.assertEqual(body["stored"], 1)

        get_req = urllib.request.Request(
            f"{base}/v1/timeline-day-context?limit=10",
            headers={"Authorization": "Bearer test-pairing-key"},
            method="GET",
        )
        with opener.open(get_req) as resp:
            self.assertEqual(resp.status, 200)
            listed = json.loads(resp.read().decode())
            self.assertEqual(len(listed["items"]), 1)
            self.assertEqual(listed["items"][0]["day_key"], "2026-12-20")

        bad_req = urllib.request.Request(
            f"{base}/v1/timeline-day-context",
            data=json.dumps({"device_id": self.device_id, "items": [{"day_key": "bad"}]}).encode(),
            headers=headers,
            method="POST",
        )
        with self.assertRaises(urllib.error.HTTPError) as ctx:
            opener.open(bad_req)
        self.assertEqual(ctx.exception.code, 400)

    def test_rtc_permitted_route_allowlist(self) -> None:
        self.assertEqual(
            permitted_route("POST", "/context/v1/timeline-day-context"),
            ("/v1/timeline-day-context", True, False),
        )
        self.assertEqual(
            permitted_route("GET", "/context/v1/timeline-day-context"),
            ("/v1/timeline-day-context", True, False),
        )
        self.assertEqual(
            permitted_route("GET", "/context/v1/timeline-day-context?limit=90"),
            ("/v1/timeline-day-context?limit=90", True, False),
        )
        self.assertIsNone(permitted_route("DELETE", "/context/v1/timeline-day-context"))
        self.assertIsNone(permitted_route("POST", "/context/v1/timeline-day-context?extra=1"))
        self.assertIsNone(permitted_route("GET", "/context/v1/timeline-day-context?limit=9999"))
        self.assertIsNone(permitted_route("GET", "/v1/timeline-day-context"))

    def test_disabling_health_scrubs_exercise_from_timeline_day_contexts(self) -> None:
        day_ctx.sync_timeline_day_contexts(
            self.store,
            {
                "device_id": self.device_id,
                "items": [
                    self.sample_item(
                        "2026-12-20",
                        is_finalized=True,
                        total_minutes=40,
                        workouts=[
                            {
                                "start_at": 1797935400.0,
                                "duration_minutes": 40,
                                "activity_type": "running",
                                "timezone_offset_seconds": 28800,
                            }
                        ],
                    ),
                    {
                        "day_key": "2026-12-19",
                        "exercise": {
                            "total_minutes": 30,
                            "workout_count": 1,
                            "workouts": [
                                {
                                    "start_at": 1797849000.0,
                                    "duration_minutes": 30,
                                    "activity_type": "yoga",
                                    "timezone_offset_seconds": 28800,
                                }
                            ],
                        },
                        "is_finalized": False,
                        "updated_at": 1797931100.0,
                    },
                ],
            },
        )
        health_store.sync_health(
            self.store,
            {
                "device_id": self.device_id,
                "revision": 1,
                "state": "disabled",
                "observed_at": 1797932000.0,
                "window_start": 1797845600.0,
                "window_end": 1797932000.0,
                "timezone": "Asia/Shanghai",
                "observations": [],
                "sleep_sessions": [],
                "workouts": [],
                "activity_summaries": [],
            },
        )
        after = day_ctx.read_timeline_day_contexts(self.store)["items"]
        # Exercise-only day (2026-12-19) is removed; weather+sun day (2026-12-20) stays with exercise=None.
        self.assertEqual([d["day_key"] for d in after], ["2026-12-20"])
        self.assertIsNone(after[0]["exercise"])
        self.assertIsNotNone(after[0]["weather"])


if __name__ == "__main__":
    unittest.main()

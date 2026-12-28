"""Unit and integration tests for first-principles event segmentation and semantic refinement."""
import copy
import datetime as dt
import json
from pathlib import Path
import sys
import tempfile
import threading
import time
import unittest
import urllib.request
import uuid

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Apps/MacApp/Context"))

from context_store import ContextStore, digest, natural_groups
from context_server import ContextService
import recording_summary
import timeline_events as te


class MockRefinementRuns:
    def __init__(self, output_fn):
        self.output_fn = output_fn
        self.runs = {}
        self.inputs = []
        self.status = "completed"
        self.provider_issue = None

    def __call__(self, path, body=None, operation=None):
        if path == "/v1/capabilities":
            return {"features": {"runs_idempotency": {"supported": True, "durable": True, "retention_seconds": 3600}}}
        if path == "/v1/runs":
            if operation not in self.runs or body.get("resume_failed_at") is not None:
                self.inputs.append(body)
                out = self.output_fn(body) if self.status == "completed" else None
                self.runs[operation] = {
                    "run_id": operation,
                    "session_id": body["session_id"],
                    "status": self.status,
                    "output": out,
                    "provider_issue": self.provider_issue,
                    "updated_at": 1_796_000_500.0,
                }
            return {"run_id": operation, "status": self.runs[operation]["status"]}
        return self.runs[path.split("/")[-1]]


class TimelineEventsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.store = ContextStore(self.tmp.name)
        self.addCleanup(self.store.close)
        self.lib_id = str(uuid.uuid4())
        self.device_id = str(uuid.uuid4())
        self.tz_offset = 28_800
        self.tz = dt.timezone(dt.timedelta(seconds=self.tz_offset))

    def _ts(self, hour, minute, second=0, day=23):
        return dt.datetime(2026, 12, day, hour, minute, second, tzinfo=self.tz).timestamp()

    def _span(self, text, start, end=None, *, chunk_id=None, speaker=None, is_owner=None):
        sp = {
            "id": str(uuid.uuid4()),
            "text": f"[{speaker}] {text}" if speaker else text,
            "recorded_at": start,
            "end_at": end if end is not None else start + 2.0,
            "timezone_offset": self.tz_offset,
        }
        if chunk_id is not None:
            sp["chunk_id"] = chunk_id
        if speaker is not None:
            sp["speaker"] = speaker
        if is_owner is not None:
            sp["is_owner"] = is_owner
        return sp

    def _sync_spans(self, session_id, spans, version=1):
        payload = {
            "library_id": self.lib_id,
            "session_id": session_id,
            "device_id": self.device_id,
            "generation": 1,
            "version": version,
            "deleted": False,
            "recorded_at": spans[0]["recorded_at"],
            "spans": spans,
            "text_sha256": digest("\n".join(s["text"] for s in spans)),
        }
        return self.store.sync_source(payload), payload

    def _insert_acoustic_chunk(self, source_id, session_id, chunk_id, seq, recorded_at, acoustic_tags):
        self.store.db.execute(
            """INSERT INTO audio_chunks(
                   chunk_id, library_id, session_id, source_id, device_id, chunk_seq,
                   recorded_at, duration_sec, timezone_offset, source_kind, codec, sample_rate,
                   sha256, byte_size, relative_path, vad_status, transcription_status,
                   acoustic_tags, acoustic_status, created_at, updated_at
               ) VALUES(?,?,?,?,?,?,?,?,?, 'watch','aac',16000, 'aa', 1000, 'a.m4a', 'speech', 'done', ?, 'done', 0, 0)""",
            (
                chunk_id, self.lib_id, session_id, source_id, self.device_id, seq,
                recorded_at, 60.0, self.tz_offset, json.dumps(acoustic_tags, ensure_ascii=False),
            ),
        )

    def test_hallucination_loops_and_prompt_leaks_cleaned_while_keeping_real_short_speech_and_exact_offsets(self):
        base = self._ts(9, 0, 0)
        # 1. Ingestion sanitizer strips prompt leak and drops dense 12x `嗯` loop, keeping real short speech
        # including real lexical replies (`好`, `对`, `拜拜` across multiple speakers).
        raw_segments = [
            {"start_sec": 0.0, "end_sec": 1.0, "text": "（主要语言：中文）", "speaker_tag": "S01"},
            {"start_sec": 2.0, "end_sec": 4.0, "text": "好，明天见（主要语言：中文）", "speaker_tag": "S01"},
            *[{"start_sec": 10.0 + i * 0.5, "end_sec": 10.5 + i * 0.5, "text": "嗯", "speaker_tag": "S01"} for i in range(12)],
            {"start_sec": 25.0, "end_sec": 26.0, "text": "嗯", "speaker_tag": "S01"},
            {"start_sec": 28.0, "end_sec": 29.0, "text": "对", "speaker_tag": "S01"},
            {"start_sec": 31.0, "end_sec": 32.0, "text": "好的", "speaker_tag": "S01"},
            *[{"start_sec": 40.0 + i * 1.4, "end_sec": 40.6 + i * 1.4, "text": "拜拜", "speaker_tag": f"S0{(i % 4) + 1}"} for i in range(8)],
        ]
        cleaned = te.clean_ingested_segments(raw_segments)
        self.assertEqual(["好，明天见", "嗯", "对", "好的"] + ["拜拜"] * 8, [s["text"] for s in cleaned])

        # 2. Read-time segmentation skips historical degenerate loops while preserving exact character offsets.
        hallucinated = [self._span("嗯", base + i * 0.5, base + i * 0.5 + 0.5, speaker="我", is_owner=True) for i in range(15)]
        real_span = self._span("上午十点准时评审技术方案，确保发布顺利（主要语言：中文）。", base + 600.0, base + 610.0, speaker="我", is_owner=True)
        all_spans = hallucinated + [real_span]
        session_id = str(uuid.uuid4())
        receipt, _ = self._sync_spans(session_id, all_spans)

        windows = self.store.list_sources()["items"][0]["windows"]
        self.assertEqual(1, len(windows))
        win = windows[0]
        self.assertEqual(real_span["recorded_at"], win["recorded_at"])
        self.assertNotIn("主要语言", win["preview"])
        page = self.store.read_source(receipt["source_id"], receipt["source_revision"], win["offset"], win["end"] - win["offset"])
        self.assertEqual(real_span["text"], page["text"])
        self.assertEqual([real_span["id"]], [s["id"] for s in page["spans"]])

    def test_acoustic_scene_shift_splits_at_96s_and_same_transit_merges_at_450s(self):
        session_id = str(uuid.uuid4())
        source_id = f"{self.lib_id}/{session_id}"
        c_transit1 = str(uuid.uuid4())
        c_transit2 = str(uuid.uuid4())
        c_office1 = str(uuid.uuid4())

        # Ride leg 1 (10:23), quiet 450s during same ride, ride leg 2 (10:49), then 96s gap into office (10:51)
        spans = [
            self._span("刚上车，前面有点堵车。", self._ts(10, 23, 0), self._ts(10, 23, 10), chunk_id=c_transit1),
            self._span("大概还有十五分钟到公司。", self._ts(10, 23, 20), self._ts(10, 23, 30), chunk_id=c_transit1),
            self._span("师傅走高架吧。", self._ts(10, 23, 40), self._ts(10, 23, 50), chunk_id=c_transit1),
            # 450s quiet gap in same transit ride -> must MERGE (< 600s)
            self._span("快到了，前面路口停一下。", self._ts(10, 31, 20), self._ts(10, 31, 30), chunk_id=c_transit2),
            self._span("谢谢师傅，扫码付好了。", self._ts(10, 31, 35), self._ts(10, 31, 45), chunk_id=c_transit2),
            self._span("下车进写字楼。", self._ts(10, 31, 50), self._ts(10, 32, 0), chunk_id=c_transit2),
            # 96s gap with hard transit -> office scene shift -> must SPLIT (>= 90s)
            self._span("早啊，我们开始看今天的架构评审。", self._ts(10, 33, 36), self._ts(10, 33, 45), chunk_id=c_office1),
            self._span("我先把代码仓库拉下来。", self._ts(10, 33, 50), self._ts(10, 34, 0), chunk_id=c_office1),
            self._span("看一下性能基准测试结果。", self._ts(10, 34, 5), self._ts(10, 34, 15), chunk_id=c_office1),
        ]
        self._sync_spans(session_id, spans)
        transit_ac = {"total_windows": 10, "scene_hints": ["街道/乘车交通声"], "tags": [{"label": "traffic", "window_ratio": 0.6}]}
        office_ac = {"total_windows": 10, "scene_hints": ["键盘敲击(办公)"], "tags": [{"label": "typing_computer_keyboard", "window_ratio": 0.6}]}
        self._insert_acoustic_chunk(source_id, session_id, c_transit1, 0, self._ts(10, 23, 0), transit_ac)
        self._insert_acoustic_chunk(source_id, session_id, c_transit2, 1, self._ts(10, 31, 0), transit_ac)
        self._insert_acoustic_chunk(source_id, session_id, c_office1, 2, self._ts(10, 33, 0), office_ac)

        windows = self.store.list_sources()["items"][0]["windows"]
        self.assertEqual(2, len(windows))
        self.assertEqual("transit", windows[0]["scene"])
        self.assertEqual(self._ts(10, 23, 0), windows[0]["recorded_at"])
        self.assertEqual(self._ts(10, 32, 0), windows[0]["end_at"])
        self.assertEqual("office", windows[1]["scene"])
        self.assertEqual(self._ts(10, 33, 36), windows[1]["recorded_at"])

        # Dishes/cutlery alone must not falsely classify office lunch as home.
        self.assertIsNone(te.classify_chunk_scene({"total_windows": 10, "scene_hints": ["厨房/餐具声"], "tags": [{"label": "kitchen_dishes", "window_ratio": 0.4}]}))

        # Home <-> office without transit (typing at home desk with cat) must NOT hard-split at 120s.
        desk_session = str(uuid.uuid4())
        desk_src = f"{self.lib_id}/{desk_session}"
        c_home, c_office = str(uuid.uuid4()), str(uuid.uuid4())
        desk_spans = [
            self._span("在书房敲代码，猫咪刚好叫了一声。", self._ts(16, 0, 0), self._ts(16, 0, 10), chunk_id=c_home),
            self._span("继续调试这个接口。", self._ts(16, 0, 20), self._ts(16, 0, 30), chunk_id=c_home),
            self._span("顺手跑一下单元测试。", self._ts(16, 0, 40), self._ts(16, 0, 50), chunk_id=c_home),
            # 120s quiet pause at the same home desk -> cat silent, only typing detected -> must stay 1 event!
            self._span("测试全绿了，准备提交代码。", self._ts(16, 2, 50), self._ts(16, 3, 0), chunk_id=c_office),
            self._span("再检查一下文档。", self._ts(16, 3, 10), self._ts(16, 3, 20), chunk_id=c_office),
            self._span("可以推送分支了。", self._ts(16, 3, 30), self._ts(16, 3, 40), chunk_id=c_office),
        ]
        self._sync_spans(desk_session, desk_spans)
        home_ac = {"total_windows": 10, "scene_hints": ["猫咪叫声", "键盘敲击(办公)"], "tags": [{"label": "cat_meow", "window_ratio": 0.2}, {"label": "typing_computer_keyboard", "window_ratio": 0.5}]}
        self._insert_acoustic_chunk(desk_src, desk_session, c_home, 0, self._ts(16, 0, 0), home_ac)
        self._insert_acoustic_chunk(desk_src, desk_session, c_office, 1, self._ts(16, 2, 0), office_ac)
        desk_item = next(i for i in self.store.list_sources()["items"] if i["id"] == desk_src)
        self.assertEqual(1, len(desk_item["windows"]))

    def test_interlocutor_turnover_splits_at_150s_and_explicit_end_at_not_inflated(self):
        # Substantial meeting with Alice, 180s gap, substantial meeting with Bob -> splits!
        t0 = self._ts(14, 0, 0)
        spans_a = [
            self._span(f"关于产品设计第{i}个细节我们今天认真确认一下完整执行方案、研发排期和验收标准。", t0 + i * 10, t0 + i * 10 + 5, speaker="Alice", is_owner=False)
            for i in range(10)
        ]
        t1 = spans_a[-1]["end_at"] + 180.0
        spans_b = [
            self._span(f"接下来核对财务预算第{i}项合同条款、法务审批流程与付款里程碑节点。", t1 + i * 10, t1 + i * 10 + 5, speaker="Bob", is_owner=False)
            for i in range(10)
        ]
        groups = natural_groups(spans_a + spans_b, early_hour=8)
        self.assertEqual(2, len(groups))
        self.assertEqual(spans_a[0]["id"], groups[0]["first_span_id"])
        self.assertEqual(spans_b[0]["id"], groups[1]["first_span_id"])

        # Explicit end_at must NOT be inflated by len(text)*0.22 to mask a real 301s silence gap.
        long_text = "这是一段很长但语速很快的录音句子，" * 15  # ~255 chars -> old est_end would add 56s
        s1 = self._span(long_text, self._ts(12, 5, 0), self._ts(12, 5, 10))
        s2 = self._span("五分钟后开始的新话题。", self._ts(12, 10, 11), self._ts(12, 10, 15))
        g_explicit = natural_groups([s1, s2], early_hour=8)
        self.assertEqual(2, len(g_explicit))

    def test_layer2_semantic_refinement_commits_splits_merges_chapters_and_updates_events_only(self):
        session_id = str(uuid.uuid4())
        # Build a 75-minute continuous block (13:00-14:15) with an internal 90s pause at 13:37,
        # so BOTH halves remain >= 35m after splitting (enabling Pass 2 chapter extraction cleanly),
        # plus a short 5-min follow-up at 14:22 (7-min gap -> merge candidate).
        spans = []
        t = self._ts(13, 0, 0)
        for i in range(36):
            spans.append(self._span(f"前半场复盘财务与招聘进展第{i}条具体事项和负责人安排。" * 4, t, t + 10, speaker="我", is_owner=True))
            t += 62.0
        split_span = self._span("现在切换会议室，开始和外部客户对齐研发需求与里程碑。" * 4, t + 90.0, t + 100.0, speaker="小林", is_owner=False)
        spans.append(split_span)
        t = split_span["recorded_at"] + 62.0
        for i in range(36):
            spans.append(self._span(f"后半场客户研发接口讨论第{i}个需求细节和交付日期。" * 4, t, t + 10, speaker="小林", is_owner=False))
            t += 62.0
        followup_span = self._span("刚才会议忘补充一点，接口文档今晚前发出。", t + 420.0, t + 430.0, speaker="我", is_owner=True)
        spans.append(followup_span)

        receipt, _ = self._sync_spans(session_id, spans)
        source_id = receipt["source_id"]
        now_ts = followup_span["end_at"] + 600.0
        self.store.db.execute("UPDATE sources SET updated=? WHERE id=?", (now_ts - 60.0, source_id))

        before_wm = self.store.sources_watermark()
        before_meta = self.store.list_sources(metadata_only=True)["items"][0]
        before_ev = self.store.read_source(source_id, receipt["source_revision"], events_only=True)
        self.assertEqual(before_meta["events_hash"], before_ev["events_hash"])
        self.assertEqual(2, len(before_ev["event_windows"]))

        # Pass 1: Unified Global Outline receives full checkpoints + candidate_breaks + merge_candidates.
        def _fake_llm_pass1(body):
            ev = json.loads(body["input"].split("EVIDENCE_JSON=")[1])
            self.assertEqual(1, len(ev["outline_events"]))
            outline = ev["outline_events"][0]
            self.assertGreaterEqual(len(outline["checkpoints"]), 6)
            break_ids = [b["span_id"] for b in outline["candidate_breaks"]]
            self.assertIn(split_span["id"], break_ids)
            merge_id = ev["merge_candidates"][0]["span_id"]
            return json.dumps({
                "events": {
                    outline["first_span_id"]: {
                        "splits": [split_span["id"], "fabricated-unknown-id"],
                        "chapters": [{"at": outline["start_at"], "title": "切分时不得落盘的旧章节"}],
                    },
                },
                "merges": {
                    merge_id: "merge",
                },
            }, ensure_ascii=False)

        mock_runs1 = MockRefinementRuns(_fake_llm_pass1)
        job1 = te.next_refinement_job(self.store, now=now_ts)
        self.assertIsNotNone(job1)
        # Merely enqueuing a pending job must NOT churn events_hash or sources_watermark!
        self.assertEqual(before_wm, self.store.sources_watermark())
        self.assertEqual(before_meta["events_hash"], self.store.list_sources(metadata_only=True)["items"][0]["events_hash"])
        self.assertTrue(te.advance_refinement(self.store, job1, mock_runs1))
        self.assertTrue(mock_runs1.inputs[0]["session_id"].startswith("momo-summary-events-"))

        # Watermark & events_hash must update; events_only reflects split + merge, and pre-split chapter was ignored.
        after_pass1_wm = self.store.sources_watermark()
        self.assertNotEqual(before_wm, after_pass1_wm)
        after_meta = self.store.list_sources(metadata_only=True)["items"][0]
        self.assertNotEqual(before_meta["events_hash"], after_meta["events_hash"])
        after_ev = self.store.read_source(source_id, receipt["source_revision"], events_only=True)
        self.assertEqual(after_meta["events_hash"], after_ev["events_hash"])
        self.assertEqual([], after_ev["spans"])
        self.assertEqual(2, len(after_ev["event_windows"]))
        self.assertEqual(spans[0]["id"], after_ev["event_windows"][0]["first_span_id"])
        self.assertEqual(split_span["id"], after_ev["event_windows"][1]["first_span_id"])
        self.assertEqual(followup_span["id"], after_ev["event_windows"][1]["last_span_id"])
        self.assertNotIn("chapters", after_ev["event_windows"][0])

        # Pass 2: Both post-split >=30m events keep `splits: []` and receive chapters + `reviewed_end_at` freeze in one pass!
        def _fake_llm_pass2(body):
            ev = json.loads(body["input"].split("EVIDENCE_JSON=")[1])
            self.assertEqual(2, len(ev["outline_events"]))
            ev0, ev1 = ev["outline_events"][0], ev["outline_events"][1]
            return "以下是全局轮廓结果：\n```json\n" + json.dumps({
                "events": {
                    ev0["first_span_id"]: {
                        "splits": [],
                        "chapters": [
                            {"at": ev0["start_at"], "title": "财务与招聘复盘"},
                            {"at": ev0["end_at"] + 9999, "title": "越界章节必须丢弃"},
                        ],
                    },
                    ev1["first_span_id"]: {
                        "splits": [],
                        "chapters": [
                            {"at": ev1["start_at"], "title": "客户研发需求对齐"},
                        ],
                    },
                },
                "merges": {},
            }, ensure_ascii=False) + "\n```"

        mock_runs2 = MockRefinementRuns(_fake_llm_pass2)
        job2 = te.next_refinement_job(self.store, now=now_ts)
        self.assertIsNotNone(job2)
        self.assertTrue(te.advance_refinement(self.store, job2, mock_runs2))

        listed_wins = self.store.list_sources()["items"][0]["windows"]
        self.assertEqual(2, len(listed_wins))
        self.assertEqual(["财务与招聘复盘"], [c["title"] for c in listed_wins[0].get("chapters", [])])
        self.assertEqual(["客户研发需求对齐"], [c["title"] for c in listed_wins[1].get("chapters", [])])

        # Re-scanning immediately does not re-trigger because both events are frozen at `reviewed_end_at == end_at`.
        self.assertIsNone(te.next_refinement_job(self.store, now=now_ts))

    def test_layer1_sustained_transit_with_neutral_walking_buffer_splits_venues_without_double_split(self):
        session_id = str(uuid.uuid4())
        source_id = f"{self.lib_id}/{session_id}"
        c_wedding = str(uuid.uuid4())
        c_taxi1 = str(uuid.uuid4())
        c_taxi2 = str(uuid.uuid4())
        c_walk = str(uuid.uuid4())
        c_cafe = str(uuid.uuid4())

        # Continuous wedding (neutral None) -> 35s gap -> 13:04-13:12 taxi (sustained transit) ->
        # 50s gap -> 13:13-13:16 walking (neutral None) -> 217s pause -> 13:19:37 netcafe (None) ->
        # 120s pause inside netcafe -> must split into exactly 2 events (NOT 1 and NOT 3!).
        spans = [
            self._span("我们看下三十人草坪婚礼的布置和餐饮预算。", self._ts(13, 2, 0), self._ts(13, 2, 15), chunk_id=c_wedding, speaker="鼠子"),
            self._span("好的，大概十五万以内含四大和场地。", self._ts(13, 3, 0), self._ts(13, 3, 15), chunk_id=c_wedding, speaker="我", is_owner=True),
            # 35s gap into taxi (below 90s scene-shift threshold!)
            self._span("刚上车，去网吧和朋友会合。", self._ts(13, 3, 50), self._ts(13, 4, 15), chunk_id=c_taxi1, speaker="我", is_owner=True),
            self._span("高架有点堵，大概十分钟到。", self._ts(13, 8, 0), self._ts(13, 8, 15), chunk_id=c_taxi2, speaker="鼠子"),
            self._span("快到了，前面路口停一下。", self._ts(13, 11, 45), self._ts(13, 12, 0), chunk_id=c_taxi2, speaker="我", is_owner=True),
            # Continuous walking/mall (<90s gaps, neutral None)
            self._span("下车进商场，先去趟洗手间。", self._ts(13, 12, 50), self._ts(13, 13, 10), chunk_id=c_walk, speaker="鼠子"),
            self._span("扶梯在右边，直接上三楼。", self._ts(13, 14, 20), self._ts(13, 14, 35), chunk_id=c_walk, speaker="我", is_owner=True),
            self._span("走吧，前面就是网吧入口。", self._ts(13, 15, 45), self._ts(13, 16, 0), chunk_id=c_walk, speaker="我", is_owner=True),
            # 217s pause into netcafe (neutral scene) -> must SPLIT because sustained transit occurred <= 15m before!
            self._span("你快上号吧，我等你开五排。", self._ts(13, 19, 37), self._ts(13, 19, 45), chunk_id=c_cafe, speaker="鼠子"),
            self._span("来了来了，这把选下路双人组。", self._ts(13, 20, 0), self._ts(13, 20, 10), chunk_id=c_cafe, speaker="我", is_owner=True),
            # 120s pause inside netcafe (still within 15m of 13:12 taxi, but taxi ended BEFORE netcafe started!) -> must NOT split!
            self._span("这波团战打得漂亮，推掉高地。", self._ts(13, 22, 10), self._ts(13, 22, 20), chunk_id=c_cafe, speaker="我", is_owner=True),
        ]
        self._sync_spans(session_id, spans)
        transit_ac = {"total_windows": 10, "scene_hints": ["街道/乘车交通声"], "tags": [{"label": "traffic", "window_ratio": 0.65}]}
        self._insert_acoustic_chunk(source_id, session_id, c_taxi1, 1, self._ts(13, 3, 45), transit_ac)
        self._insert_acoustic_chunk(source_id, session_id, c_taxi2, 2, self._ts(13, 11, 30), transit_ac)

        windows = self.store.list_sources()["items"][0]["windows"]
        self.assertEqual(2, len(windows))
        self.assertEqual(self._ts(13, 2, 0), windows[0]["recorded_at"])
        self.assertEqual(self._ts(13, 16, 0), windows[0]["end_at"])
        self.assertEqual(self._ts(13, 19, 37), windows[1]["recorded_at"])
        self.assertEqual(self._ts(13, 22, 20), windows[1]["end_at"])

    def test_layer2_global_outline_rechecks_growing_event_with_travel_and_visit_anchors_without_keep_lock(self):
        from phone_sources import sync_phone_source

        session_id = str(uuid.uuid4())
        # Part 1: 11:40 - 12:30 (50m wedding discussion, no transit acoustic tags)
        spans = []
        t = self._ts(11, 40, 0)
        for i in range(25):
            spans.append(self._span(f"讨论草坪婚礼第{i}项预算和场地细节安排。" * 3, t, t + 12, speaker="鼠子"))
            t += 120.0
        # Add a 75s pause at 12:31:15 (shortly after leaving wedding studio) and a short 10m extension
        # First global review happens while event is 60m -> model initially keeps it whole (NO permanent keep lock!).
        split_span = self._span("换完场地我们开黑打几把英雄联盟五排吧。" * 3, self._ts(12, 32, 0), self._ts(12, 32, 12), speaker="我", is_owner=True)
        spans.append(split_span)
        t = self._ts(12, 34, 0)
        for i in range(5):
            spans.append(self._span(f"刚上号准备选英雄第{i}句。" * 2, t, t + 10, speaker="我", is_owner=True))
            t += 120.0

        receipt1, _ = self._sync_spans(session_id, spans, version=1)
        source_id = receipt1["source_id"]
        now1 = self._ts(12, 50, 0)
        self.store.db.execute("UPDATE sources SET updated=? WHERE id=?", (now1 - 30.0, source_id))

        # First review: model does not split yet -> records reviewed_end_at (~12:42) without locking split_span to keep!
        mock_keep = MockRefinementRuns(lambda body: json.dumps({
            "events": {spans[0]["id"]: {"splits": [], "chapters": [{"at": spans[0]["recorded_at"], "title": "婚礼筹备讨论"}]}},
            "merges": {},
        }, ensure_ascii=False))
        job1 = te.next_refinement_job(self.store, now=now1)
        self.assertIsNotNone(job1)
        te.advance_refinement(self.store, job1, mock_keep)

        # Now event grows by another 60 minutes of gaming (12:44 -> 13:44), AND phone syncs a visit move + automotive travel!
        for i in range(30):
            spans.append(self._span(f"英雄联盟五排团战配合第{i}波大龙推进和海克斯大乱斗。" * 3, t, t + 12, speaker="我", is_owner=True))
            t += 120.0
        self._sync_spans(session_id, spans, version=2)
        now2 = t + 600.0
        self.store.db.execute("UPDATE sources SET updated=? WHERE id=?", (now2 - 30.0, source_id))

        # Sync phone visits (two places ~3.2 km apart) + automotive motion segment
        sync_phone_source(self.store, {
            "device_id": self.device_id,
            "kind": "visits",
            "revision": 1,
            "state": "enabled",
            "observed_at": now2,
            "window_start": self._ts(8, 0, 0),
            "window_end": now2,
            "timezone": "Asia/Shanghai",
            "records": [
                {"id": "v1", "source_name": "corelocation", "start": self._ts(11, 38, 0), "end": self._ts(12, 29, 0),
                 "latitude": 31.2200, "longitude": 121.4500, "accuracy": 20.0},
                {"id": "v2", "source_name": "corelocation", "start": self._ts(12, 31, 30), "end": self._ts(13, 45, 0),
                 "latitude": 31.2480, "longitude": 121.4600, "accuracy": 20.0},
            ],
        })
        sync_phone_source(self.store, {
            "device_id": self.device_id,
            "kind": "motion",
            "revision": 1,
            "state": "enabled",
            "observed_at": now2,
            "window_start": self._ts(8, 0, 0),
            "window_end": now2,
            "timezone": "Asia/Shanghai",
            "records": [
                {"id": "m1", "source_name": "coremotion", "title": "automotive",
                 "start": self._ts(12, 29, 0), "end": self._ts(12, 31, 30)},
            ],
        })

        # Second global outline pass MUST fire (growth >= 45m, NOT locked by earlier keep!),
        # include travel_anchors + visit_anchors (with moved_m, zero raw lat/lon!), and allow splitting at split_span!
        captured = {}
        def _fake_split_on_growth(body):
            raw_json = body["input"].split("EVIDENCE_JSON=")[1]
            self.assertNotIn("31.22", raw_json, "Raw visit latitude must never be sent to LLM")
            self.assertNotIn("121.45", raw_json, "Raw visit longitude must never be sent to LLM")
            ev = json.loads(raw_json)
            captured["outline"] = ev["outline_events"][0]
            return json.dumps({
                "events": {spans[0]["id"]: {"splits": [split_span["id"]], "chapters": []}},
                "merges": {},
            }, ensure_ascii=False)

        job2 = te.next_refinement_job(self.store, now=now2)
        self.assertIsNotNone(job2, "Growing event must be re-evaluated globally without permanent keep lock")
        self.assertTrue(te.advance_refinement(self.store, job2, MockRefinementRuns(_fake_split_on_growth)))

        outline = captured["outline"]
        self.assertTrue(any(ta["kind"] == "automotive" for ta in outline.get("travel_anchors", [])))
        self.assertTrue(any(va.get("moved_m", 0) > 1000 for va in outline.get("visit_anchors", [])))
        self.assertIn(split_span["id"], [b["span_id"] for b in outline["candidate_breaks"]])

        wins = self.store.list_sources()["items"][0]["windows"]
        self.assertEqual(2, len(wins))
        self.assertEqual(spans[0]["id"], wins[0]["id"].split("#")[1])
        self.assertEqual(split_span["id"], wins[1]["id"].split("#")[1])

    def test_layer1_transit_buffer_negative_cases_and_merge_exclusion(self):
        # 1. Pre-taxi indoor pause within 180s of a FUTURE taxi must NOT split two indoor blocks prematurely.
        s_in1 = self._span("还在婚庆店里看场地照片。", self._ts(13, 0, 0), self._ts(13, 0, 10))
        s_in2 = self._span("准备结账出门打车了。", self._ts(13, 2, 0), self._ts(13, 2, 10))
        future_taxi = [(self._ts(13, 4, 30), self._ts(13, 12, 0))]
        groups_pre = te.segment_events([s_in1, s_in2], early_hour=8, transit_intervals=future_taxi)
        self.assertEqual(1, len(groups_pre), "Future transit after nxt ended must not split earlier indoor blocks")

        # 2. A 60s taxi chunk tail grazing the first 10s of an already-split indoor venue must NOT double-split it!
        s_taxi = self._span("快到路口了下车。", self._ts(13, 5, 0), self._ts(13, 5, 10))
        s_cafe1 = self._span("进网吧开机上号。", self._ts(13, 7, 20), self._ts(13, 7, 30))
        s_cafe2 = self._span("两分钟后开始第一把排位。", self._ts(13, 9, 30), self._ts(13, 9, 40))
        grazing_taxi = [(self._ts(13, 4, 0), self._ts(13, 7, 30))]
        groups_graze = te.segment_events([s_taxi, s_cafe1, s_cafe2], early_hour=8, transit_intervals=grazing_taxi)
        self.assertEqual(2, len(groups_graze), "Tail-grazing taxi chunk must not double-split the indoor venue")
        self.assertEqual([s_cafe1["id"], s_cafe2["id"]], [s["id"] for s in groups_graze[1]["spans"]])

        # 3. Layer 2 merge_candidates must NOT propose merging two venues separated by sustained transit + neutral buffer.
        s_a = self._span("前半场在婚庆店聊完预算。", self._ts(12, 55, 0), self._ts(12, 55, 15))
        s_b = self._span("十分钟后在网吧开黑上号。", self._ts(13, 2, 0), self._ts(13, 2, 15))
        transit_between = [(self._ts(12, 56, 0), self._ts(13, 0, 0))]
        cands = te.extract_refinement_candidates(
            [s_a, s_b], early_hour=8, transit_intervals=transit_between, now=self._ts(13, 15, 0)
        )
        self.assertEqual([], cands["merge_candidates"], "Must not propose merging across sustained transit")

    def test_layer2_accept_refinement_omitted_events_malformed_and_legacy_split_clears_chapters(self):
        session_id = str(uuid.uuid4())
        t = self._ts(14, 0, 0)
        spans = []
        for i in range(20):
            spans.append(self._span(f"长会议讨论主题内容第{i}条具体细节与分工排期。" * 3, t, t + 10, speaker="我", is_owner=True))
            t += 65.0
        split_sp = self._span("切换议题讨论下一季度的海外增长策略与渠道投放。" * 3, t + 90.0, t + 100.0, speaker="小林", is_owner=False)
        spans.append(split_sp)
        t = split_sp["recorded_at"] + 65.0
        for i in range(20):
            spans.append(self._span(f"海外渠道投放第{i}项预算和实验指标规划。" * 3, t, t + 10, speaker="小林", is_owner=False))
            t += 65.0

        receipt, _ = self._sync_spans(session_id, spans)
        source_id = receipt["source_id"]
        now_ts = spans[-1]["end_at"] + 600.0
        self.store.db.execute("UPDATE sources SET updated=? WHERE id=?", (now_ts - 30.0, source_id))

        # 1. Model returns empty `{}` (omitting `events`) -> MUST still record `reviewed_end_at` so it doesn't loop!
        job1 = te.next_refinement_job(self.store, now=now_ts)
        self.assertIsNotNone(job1)
        te.advance_refinement(self.store, job1, MockRefinementRuns(lambda _body: "{}"))
        self.assertIsNone(te.next_refinement_job(self.store, now=now_ts), "Omitted `events` must still freeze reviewed_end_at")

        # 2. Legacy `"decisions": {break_id: "split"}` on an outline event must clear stale `chapters`/`reviewed` for the owner!
        with self.store.write():
            self.store.db.execute(
                """UPDATE source_event_boundaries
                   SET chapters_json=?, reviewed_json='{}', state='done', fingerprint='stale-fp'
                   WHERE source_id=?""",
                (json.dumps({spans[0]["id"]: {"covered_end_at": spans[-1]["end_at"], "items": [{"at": spans[0]["recorded_at"], "title": "旧章节"}]}}), source_id),
            )
        job2 = te.next_refinement_job(self.store, now=now_ts)
        self.assertIsNotNone(job2)
        self.assertTrue(te.advance_refinement(
            self.store,
            job2,
            MockRefinementRuns(lambda _body: json.dumps({"decisions": {split_sp["id"]: "split"}})),
        ))
        row = self.store.db.execute("SELECT chapters_json, reviewed_json FROM source_event_boundaries WHERE source_id=?", (source_id,)).fetchone()
        self.assertNotIn(spans[0]["id"], json.loads(row["chapters_json"]))
        self.assertNotIn(spans[0]["id"], json.loads(row["reviewed_json"]))

    def test_swr_summary_never_leaks_presplit_summary_and_overrides_stay_consistent(self):
        # 1. Summarize a 20-min window, then split it in half via Layer 2 -> first half must NOT show pre-split summary!
        session_id = str(uuid.uuid4())
        s1 = self._span("前半场讨论季度财务预算和整体核心目标安排。", self._ts(14, 0, 0), self._ts(14, 0, 10))
        s2 = self._span("后半场切换成客户研发接口评审与联调验收安排。", self._ts(14, 2, 0), self._ts(14, 2, 10))
        r1, _ = self._sync_spans(session_id, [s1, s2], version=1)
        source_id = r1["source_id"]
        self.store.list_sources(summarize=True)
        job = recording_summary.next_job(self.store, now=self._ts(14, 20, 0))
        self.assertIsNotNone(job)
        recording_summary.accept_result(self.store, job, "## 财务与客户合并总结\n\n包含两场会议。")
        # Simulate Layer 2 split at s2: first window shrinks from 14:02:10 -> 14:00:10!
        with self.store.write():
            self.store.db.execute(
                """INSERT INTO source_event_boundaries(
                       source_id, early_hour, fingerprint, state, decisions_json, chapters_json,
                       updated_at, committed_at, defer_until
                   ) VALUES(?, 8, 'fp', 'done', ?, '{}', ?, ?, 0)""",
                (source_id, json.dumps({s2["id"]: "split"}), self._ts(14, 25, 0), self._ts(14, 25, 0)),
            )
        wins = self.store.list_sources()["items"][0]["windows"]
        self.assertEqual(2, len(wins))
        self.assertIsNone(wins[0]["summary"], "Shrunk post-split window must never display stale pre-split summary")

        # 2. Speaker overrides applied consistently across list_sources, build_windows, read_source, and events_hash.
        sess2 = str(uuid.uuid4())
        t0 = self._ts(15, 0, 0)
        sp_a = [
            self._span(
                f"关于产品设计第{i}个细节我们确认完整执行方案、研发排期里程碑与核心验收标准。",
                t0 + i * 10,
                t0 + i * 10 + 5,
                speaker="说话人 1",
                is_owner=False,
            )
            for i in range(12)
        ]
        t1 = sp_a[-1]["end_at"] + 180.0
        sp_b = [
            self._span(
                f"接下来核对财务预算第{i}项合同条款、法务审批流程节点与季度付款周期安排。",
                t1 + i * 10,
                t1 + i * 10 + 5,
                speaker="说话人 2",
                is_owner=False,
            )
            for i in range(12)
        ]
        r2, p2 = self._sync_spans(sess2, sp_a + sp_b)
        sid2 = r2["source_id"]
        hash_before = self.store.list_sources(metadata_only=True)["items"]
        h_before = next(i["events_hash"] for i in hash_before if i["id"] == sid2)
        # Before relabeling: anonymous labels do not hard-split at 180s -> 1 window
        listed_before = next(i for i in self.store.list_sources()["items"] if i["id"] == sid2)
        self.assertEqual(1, len(listed_before["windows"]))
        self.store._relabel_speakers(sid2, "Alice", from_speaker="说话人 1")
        self.store._relabel_speakers(sid2, "Bob", from_speaker="说话人 2")
        listed_item = next(i for i in self.store.list_sources()["items"] if i["id"] == sid2)
        meta_item = next(i for i in self.store.list_sources(metadata_only=True)["items"] if i["id"] == sid2)
        ev_page = self.store.read_source(sid2, r2["source_revision"], events_only=True)
        self.assertNotEqual(h_before, meta_item["events_hash"])
        self.assertEqual(meta_item["events_hash"], ev_page["events_hash"])
        self.assertEqual(2, len(listed_item["windows"]))
        self.assertEqual(2, len(ev_page["event_windows"]))

        # 3. Excluded source active refinement jobs are retired immediately without being sent to LLM.
        with self.store.write():
            self.store.db.execute("INSERT OR IGNORE INTO memory_exclusions VALUES(?)", (sid2,))
            self.store.db.execute(
                """INSERT INTO source_event_boundaries(
                       source_id, early_hour, fingerprint, state, decisions_json, chapters_json,
                       input_json, updated_at, committed_at, defer_until
                   ) VALUES(?, 8, 'fp2', 'pending', '{}', '{}', '{}', ?, 0, 0)""",
                (sid2, time.time()),
            )
        self.assertIsNone(te.next_refinement_job(self.store, now=time.time()))
        st = self.store.db.execute("SELECT state FROM source_event_boundaries WHERE source_id=?", (sid2,)).fetchone()["state"]
        self.assertEqual("done", st)

    def test_stale_while_revalidate_summary_retained_while_live_window_grows(self):
        session_id = str(uuid.uuid4())
        s1 = self._span("下午四点开始欧莱雅项目评审，先对齐整体排期与核心目标。", self._ts(16, 5, 0), self._ts(16, 5, 10))
        r1, _ = self._sync_spans(session_id, [s1], version=1)
        self.store.list_sources(summarize=True)
        job = recording_summary.next_job(self.store, now=self._ts(16, 20, 0))
        self.assertIsNotNone(job)
        recording_summary.accept_result(self.store, job, "## 欧莱雅项目评审\n\n对齐了排期与核心目标。")
        with self.store.write():
            self.store.db.execute("UPDATE recording_summaries SET finished=? WHERE id=?", (self._ts(16, 20, 0), job["id"]))

        # Live window grows with new span -> exact fp changes, but list_sources retains stale summary!
        s2 = self._span("刚刚补充确认了联调环境与验收人名单。", self._ts(16, 7, 0), self._ts(16, 7, 10))
        self._sync_spans(session_id, [s1, s2], version=2)
        refreshed_wins = self.store.list_sources(summarize=True)["items"][0]["windows"]
        self.assertEqual(1, len(refreshed_wins))
        self.assertEqual("## 欧莱雅项目评审\n\n对齐了排期与核心目标。", refreshed_wins[0]["summary"])
        # And the updated revision is still queued in the background once cooldown elapses.
        new_job = recording_summary.next_job(self.store, now=self._ts(17, 0, 0))
        self.assertIsNotNone(new_job)

    def test_http_events_only_endpoint_returns_compact_event_windows(self):
        (Path(self.tmp.name) / "api-key").write_text("test-key")
        session_id = str(uuid.uuid4())
        spans = [self._span("测试 HTTP events_only 轻量化事件边界接口返回。", self._ts(11, 0, 0), self._ts(11, 0, 5))]
        receipt, _ = self._sync_spans(session_id, spans)
        service = ContextService(
            self.tmp.name,
            {
                "data_url": "http://127.0.0.1:0",
                "base_url": "http://127.0.0.1:1",
                "workspace_id": str(uuid.uuid4()),
                "assistant_id": str(uuid.uuid4()),
            },
        )
        # Re-open store in service's context subdir so HTTP handler reads it.
        svc_store = ContextStore(service.directory)
        try:
            payload = {
                "library_id": self.lib_id,
                "session_id": session_id,
                "device_id": self.device_id,
                "generation": 1,
                "version": 1,
                "deleted": False,
                "recorded_at": spans[0]["recorded_at"],
                "spans": spans,
                "text_sha256": digest(spans[0]["text"]),
            }
            svc_receipt = svc_store.sync_source(payload)
        finally:
            svc_store.close()
        thread = threading.Thread(target=service.server.serve_forever, daemon=True)
        thread.start()
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        port = service.server.server_address[1]
        try:
            url = (
                f"http://127.0.0.1:{port}/v1/source"
                f"?source_id={svc_receipt['source_id']}&revision={svc_receipt['source_revision']}&events_only=1"
            )
            req = urllib.request.Request(url, headers={"Authorization": "Bearer test-key"})
            with opener.open(req) as resp:
                data = json.load(resp)
            self.assertEqual([], data["spans"])
            self.assertEqual(1, len(data["event_windows"]))
            self.assertTrue(data["events_hash"])
            self.assertEqual(spans[0]["id"], data["event_windows"][0]["first_span_id"])
        finally:
            service.server.shutdown()
            service.server.server_close()
            thread.join()

    def test_dispatch_summaries_collects_running_event_boundary_before_pending_summaries(self):
        (Path(self.tmp.name) / "api-key").write_text("test-key")
        session_id = str(uuid.uuid4())
        spans = [
            self._span("上午核对研发排期、接口联调与季度核心交付里程碑的详细安排。", self._ts(10, 0, 0), self._ts(10, 0, 12)),
            self._span("紧接着切换讨论客户合同续费条款、报价方案与下周拜访计划。", self._ts(10, 2, 0), self._ts(10, 2, 12)),
        ]
        service = ContextService(
            self.tmp.name,
            {
                "data_url": "http://127.0.0.1:0",
                "base_url": "http://127.0.0.1:1",
                "workspace_id": str(uuid.uuid4()),
                "assistant_id": str(uuid.uuid4()),
            },
        )
        svc_store = ContextStore(service.directory)
        try:
            payload = {
                "library_id": self.lib_id,
                "session_id": session_id,
                "device_id": self.device_id,
                "generation": 1,
                "version": 1,
                "deleted": False,
                "recorded_at": spans[0]["recorded_at"],
                "spans": spans,
                "text_sha256": digest("\n".join(s["text"] for s in spans)),
            }
            receipt = svc_store.sync_source(payload)
            source_id = receipt["source_id"]
            now_ts = self._ts(11, 0, 0)
            # Queue a pending summary job AND an already-running event boundary run at the same time.
            svc_store.list_sources(summarize=True)
            self.assertIsNotNone(recording_summary.next_job(svc_store, now=now_ts))
            with svc_store.write():
                svc_store.db.execute(
                    """INSERT INTO source_event_boundaries(
                           source_id, early_hour, fingerprint, state, run_id,
                           first_attempt, replay_before, input_json,
                           decisions_json, chapters_json,
                           updated_at, committed_at, defer_until
                       ) VALUES(?, 8, 'fp-run', 'running', 'ev-run-1', ?, ?, ?, '{}', '{}', ?, 0, 0)""",
                    (
                        source_id,
                        now_ts - 60,
                        now_ts + 600,
                        json.dumps({
                            "split_candidates": [{"span_id": spans[1]["id"]}],
                            "chapter_events": [],
                        }),
                        now_ts - 60,
                    ),
                )
            ev_row_before = svc_store.db.execute(
                "SELECT * FROM source_event_boundaries WHERE source_id=?",
                (source_id,),
            ).fetchone()
            ev_session = "momo-summary-events-" + te._refinement_operation(ev_row_before)

            notified: list[str] = []
            service.notify_domain_changed = notified.append

            def fake_request(path, body=None, *_args, **_kwargs):
                if path == "/v1/runs/ev-run-1":
                    return {
                        "run_id": "ev-run-1",
                        "session_id": ev_session,
                        "status": "completed",
                        "output": json.dumps({"decisions": {spans[1]["id"]: "split"}, "chapters": {}}),
                    }
                if path == "/v1/capabilities":
                    return {"features": {"runs_idempotency": {"durable": True, "supported": True, "retention_seconds": 3600}}}
                if path == "/v1/runs":
                    return {"run_id": "sum-run-1", "session_id": (body or {}).get("session_id", ""), "status": "running"}
                return {"run_id": "sum-run-1", "session_id": "", "status": "running"}

            service.request = fake_request
            service.background_provider_paused = lambda _now: False

            service._dispatch_summaries_step(svc_store, now_ts, 0.0)

            ev_row = svc_store.db.execute(
                "SELECT state, decisions_json FROM source_event_boundaries WHERE source_id=?",
                (source_id,),
            ).fetchone()
            self.assertEqual("done", ev_row["state"], "Completed running event boundary must be collected even while summaries are queued")
            self.assertIn("transcripts", notified)

            # 2. Still-running event boundary + idle summary queue MUST poll `/v1/runs/{id}` only ONCE per tick (never double-poll).
            with svc_store.write():
                svc_store.db.execute("UPDATE recording_summaries SET state='done'")
                svc_store.db.execute(
                    """UPDATE source_event_boundaries
                       SET state='running', run_id='ev-run-still', updated_at=?
                       WHERE source_id=?""",
                    (now_ts, source_id),
                )
            ev_row_still = svc_store.db.execute(
                "SELECT * FROM source_event_boundaries WHERE source_id=?", (source_id,)
            ).fetchone()
            ev_still_session = "momo-summary-events-" + te._refinement_operation(ev_row_still)
            poll_calls: list[str] = []

            def still_running_request(path, body=None, *_args, **_kwargs):
                poll_calls.append(path)
                return {"run_id": "ev-run-still", "session_id": ev_still_session, "status": "running"}

            service.request = still_running_request
            service.background_provider_paused = lambda _now: True  # Also verify collection still runs while provider_blocked=True!
            service._dispatch_summaries_step(svc_store, now_ts, 0.0)
            self.assertEqual(["/v1/runs/ev-run-still"], poll_calls, "Still-running event boundary must be polled exactly once per tick")

            # 3. `defer_until` backoff on a running event MUST be respected (zero 2s storm during gateway outage).
            with svc_store.write():
                svc_store.db.execute(
                    "UPDATE source_event_boundaries SET defer_until=? WHERE source_id=?",
                    (now_ts + 60.0, source_id),
                )
            poll_calls.clear()
            service._dispatch_summaries_step(svc_store, now_ts, 0.0)
            self.assertEqual([], poll_calls, "Deferred running event must wait until defer_until expires")

            # 4. Corrupt `state='running' AND run_id IS NULL` is skipped by pre-collection (no LLM slot allocation)
            #    yet still returned by `next_refinement_job(require_run_id=False)` so it self-heals!
            with svc_store.write():
                svc_store.db.execute(
                    "UPDATE source_event_boundaries SET run_id=NULL, defer_until=0 WHERE source_id=?",
                    (source_id,),
                )
            self.assertIsNone(te.next_running_refinement_job(svc_store, now=now_ts, require_run_id=True))
            healed_candidate = te.next_refinement_job(svc_store, now=now_ts, provider_blocked=True)
            self.assertIsNotNone(healed_candidate)
            self.assertEqual(source_id, healed_candidate["source_id"])

            # 5. Error isolation: an uncaught exception from `advance_refinement` itself MUST NOT starve recording_summaries!
            with svc_store.write():
                svc_store.db.execute(
                    "UPDATE source_event_boundaries SET run_id='ev-run-still', decisions_json='{}' WHERE source_id=?",
                    (source_id,),
                )
                svc_store.db.execute("DELETE FROM recording_summaries")
            svc_store.list_sources(summarize=True)
            self.assertIsNotNone(recording_summary.next_job(svc_store, now=now_ts))
            summary_admitted: list[str] = []

            def summary_only_request(path, body=None, *_args, **_kwargs):
                if path == "/v1/capabilities":
                    return {"features": {"runs_idempotency": {"durable": True, "supported": True, "retention_seconds": 3600}}}
                if path == "/v1/runs":
                    summary_admitted.append("admitted")
                    return {"run_id": "sum-run-2", "session_id": (body or {}).get("session_id", ""), "status": "running"}
                return {"run_id": "sum-run-2", "session_id": "", "status": "running"}

            orig_advance = te.advance_refinement
            def exploding_advance(*_args, **_kwargs):
                raise RuntimeError("boom")
            te.advance_refinement = exploding_advance
            try:
                service.request = summary_only_request
                service.background_provider_paused = lambda _now: False
                service._dispatch_summaries_step(svc_store, now_ts, 0.0)
            finally:
                te.advance_refinement = orig_advance
            self.assertEqual(["admitted"], summary_admitted, "Uncaught exception in event collection must not starve recording_summaries")
        finally:
            svc_store.close()
            service.server.server_close()


if __name__ == "__main__":
    unittest.main()

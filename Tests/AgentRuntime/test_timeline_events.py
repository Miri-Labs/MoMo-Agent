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

        # Pass 1: Boundary stabilization ONLY (no premature chapters on unsettled split/merge events!)
        def _fake_llm_pass1(body):
            ev = json.loads(body["input"].split("EVIDENCE_JSON=")[1])
            self.assertEqual([], ev["chapter_events"], "Must not emit chapters while split/merge candidates are unsettled")
            split_id = ev["split_candidates"][0]["span_id"]
            merge_id = ev["merge_candidates"][0]["span_id"]
            return json.dumps({
                "decisions": {
                    split_id: "split",
                    merge_id: "merge",
                    "fabricated-unknown-id": "split",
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

        # Watermark & events_hash must update; events_only reflects split + merge.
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

        # Pass 2: Now that boundaries settled, both >=35m events get chapters cleanly (with out-of-range clamped).
        def _fake_llm_pass2(body):
            ev = json.loads(body["input"].split("EVIDENCE_JSON=")[1])
            self.assertEqual(2, len(ev["chapter_events"]))
            ch0, ch1 = ev["chapter_events"][0], ev["chapter_events"][1]
            return "以下是章节结果：\n```json\n" + json.dumps({
                "decisions": {},
                "chapters": {
                    ch0["first_span_id"]: [
                        {"at": ch0["start_at"], "title": "财务与招聘复盘"},
                        {"at": ch0["end_at"] + 9999, "title": "越界章节必须丢弃"},
                    ],
                    ch1["first_span_id"]: [
                        {"at": ch1["start_at"], "title": "客户研发需求对齐"},
                    ],
                },
            }, ensure_ascii=False) + "\n```"

        mock_runs2 = MockRefinementRuns(_fake_llm_pass2)
        job2 = te.next_refinement_job(self.store, now=now_ts)
        self.assertIsNotNone(job2)
        self.assertTrue(te.advance_refinement(self.store, job2, mock_runs2))

        listed_wins = self.store.list_sources()["items"][0]["windows"]
        self.assertEqual(2, len(listed_wins))
        self.assertEqual(["财务与招聘复盘"], [c["title"] for c in listed_wins[0].get("chapters", [])])
        self.assertEqual(["客户研发需求对齐"], [c["title"] for c in listed_wins[1].get("chapters", [])])

        # Re-scanning immediately does not re-trigger chapters even when last chapter is >= 20m before end_at!
        self.assertIsNone(te.next_refinement_job(self.store, now=now_ts))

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

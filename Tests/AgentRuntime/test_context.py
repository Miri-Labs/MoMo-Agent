"""Source/memory boundaries independent of model output quality."""
import copy
from contextlib import contextmanager
import importlib.util
import json
import os
from pathlib import Path
import sys
import tempfile
import time
import unittest
import uuid


@contextmanager
def local_timezone(name):
    from unittest.mock import patch
    try:
        with patch.dict(os.environ, {'TZ': name}):
            time.tzset()
            yield
    finally:
        time.tzset()

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'Apps/MacApp/Context'))
from context_store import ContextStore, Conflict, digest


class ContextTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.store = ContextStore(self.temporary.name)
        self.payload = dict(library_id=str(uuid.uuid4()), session_id=str(uuid.uuid4()), device_id=str(uuid.uuid4()),
                            generation=0, version=1, deleted=False, recorded_at=1000,
                            spans=[dict(id=str(uuid.uuid4()), text='下周五给小林发方案。火锅还没有定。', recorded_at=1000)])
        self.payload['text_sha256'] = digest(self.payload['spans'][0]['text'])
        self.receipt = self.store.sync_source(self.payload)
    def tearDown(self):
        self.store.close(); self.temporary.cleanup()
    def organize(self):
        return self.store.organize(self.receipt['source_id'], self.receipt['source_revision'], '下周五交方案，聚餐未定。',
                [dict(text='下周五给小林发方案', quote='下周五给小林发方案。', kind='commitment', basis='reported')],
                [dict(text='准备发给小林的方案', quote='下周五给小林发方案。')])
    def test_speaker_exclusions_survive_upload_restart_and_ack(self):
        source = self.receipt['source_id']
        spans = [dict(id=str(uuid.uuid4()), speaker='Alex', text='[Alex] hi', recorded_at=t) for t in (999, 1000, 1001)]
        payload = dict(self.payload, version=2, spans=spans, text_sha256=digest('\n'.join(sp['text'] for sp in spans)))
        self.store.sync_source(payload)
        command = self.store.exclude_speaker('Alex', recorded_from='1970-01-01T00:16:40+00:00')
        self.assertEqual(command, self.store.exclude_speaker('Alex', recorded_from='1970-01-01T01:16:40+01:00'))
        self.assertEqual(self.store.read_source(source)['text'], '[Alex] hi\nhi\nhi')
        self.assertEqual(len(self.store.pending_speaker_exclusions()), 1)
        self.assertEqual(self.store.ack_speaker_relabels([command['exclusion_id']])['acknowledged'], 1)
        self.store.close()
        self.store = ContextStore(self.temporary.name)
        self.store.sync_source(dict(payload, version=3))
        self.assertEqual(self.store.pending_speaker_exclusions(), [])
        self.assertNotIn('speaker', self.store.read_source(source)['spans'][1])
        with self.assertRaises(ValueError):
            self.store.exclude_speaker('Alex', recorded_from='1970-01-01T00:16:40')
        with self.assertRaises(ValueError):
            self.store.exclude_speaker('Alex', source_id=source, span_ids=[str(uuid.uuid4())])
        self.store.exclude_speaker('Alex', source_id=source, span_ids=[spans[0]['id']])
        self.assertEqual(self.store.read_source(source)['text'], 'hi\nhi\nhi')

    def test_receipt_retry_is_idempotent_after_restart(self):
        self.store.close(); self.store = ContextStore(self.temporary.name)
        self.assertEqual(self.receipt, self.store.sync_source(self.payload))
        self.assertEqual(1, self.store.db.execute('SELECT COUNT(*) FROM jobs').fetchone()[0])
        # Out-of-order earlier Watch chunk arrival shifting session-level recorded_at or sub-ms end_at float rounding at same revision succeeds.
        earlier_session_start = copy.deepcopy(self.payload)
        span_ts = earlier_session_start['spans'][0]['recorded_at']
        earlier_session_start['recorded_at'] = span_ts - 50
        earlier_session_start['spans'][0]['end_at'] = span_ts + 4.123456
        self.assertEqual(self.receipt['source_revision'], self.store.sync_source(earlier_session_start)['source_revision'])
        float_drift = copy.deepcopy(earlier_session_start)
        float_drift['spans'][0]['end_at'] = span_ts + 4.1234564
        self.assertEqual(self.receipt['source_revision'], self.store.sync_source(float_drift)['source_revision'])
        saved_doc = json.loads(self.store.db.execute('SELECT payload FROM sources WHERE id=?', (self.receipt['source_id'],)).fetchone()[0])
        self.assertEqual(float(span_ts - 50), saved_doc['recorded_at'])
        # Mutating an actual span's recorded_at at the same revision still raises Conflict.
        changed = copy.deepcopy(self.payload); changed['spans'][0]['recorded_at'] = 999
        with self.assertRaises(Conflict): self.store.sync_source(changed)
    def test_full_pagination_never_silently_truncates(self):
        offset=0; pieces=[]
        while True:
            page=self.store.read_source(self.receipt['source_id'], self.receipt['source_revision'], offset, 5)
            pieces.append(page['text'])
            self.assertEqual(page['end'] < page['total_characters'], page['truncated'])
            if page['next_offset'] is None: break
            offset=page['next_offset']
        self.assertEqual(self.payload['spans'][0]['text'], ''.join(pieces))
    def test_wrong_checksum_or_owner_is_rejected(self):
        bad=copy.deepcopy(self.payload); bad['text_sha256']='0'*64
        with self.assertRaises(ValueError): self.store.sync_source(bad)
        bad=copy.deepcopy(self.payload); bad['device_id']=str(uuid.uuid4())
        with self.assertRaises(Conflict): self.store.sync_source(bad)
    def test_correction_invalidates_old_memory_and_old_writes(self):
        self.organize(); changed=copy.deepcopy(self.payload); changed['version']=2
        changed['spans'][0]['text']='改为下周三给小林发方案。'; changed['text_sha256']=digest(changed['spans'][0]['text'])
        self.store.sync_source(changed)
        self.assertEqual('stale', self.store.memories()['items'][0]['status'])
        with self.assertRaises(Conflict): self.organize()
        with self.assertRaises(Conflict): self.store.source(self.receipt['source_id'], self.receipt['source_revision'])
        # Within snapshot TTL, full-text reads pinning the superseded revision stay readable;
        # once purged/expired, reading the old revision raises Conflict.
        pinned = self.store.read_source(self.receipt['source_id'], self.receipt['source_revision'])
        self.assertEqual(self.receipt['source_revision'], pinned['source_revision'])
        self.store._purge_source_snapshots(self.receipt['source_id'])
        with self.assertRaises(Conflict): self.store.read_source(self.receipt['source_id'], self.receipt['source_revision'])
    def test_deletion_removes_source_evidence_and_cannot_resurrect(self):
        self.organize(); tombstone=copy.deepcopy(self.payload)
        tombstone.update(generation=1, version=0, deleted=True, spans=[], text_sha256=digest(''))
        self.store.sync_source(tombstone)
        self.assertEqual([], self.store.list_sources()['items'])
        self.assertEqual('stale', self.store.memories()['items'][0]['status'])
        with self.assertRaises(Conflict): self.store.sync_source(self.payload)
        with self.assertRaises(Conflict): self.store.read_source(self.receipt['source_id'])
    def test_evidence_is_required_and_actions_are_not_executed(self):
        with self.assertRaises(ValueError):
            self.store.organize(self.receipt['source_id'], self.receipt['source_revision'], 'bad',
                [dict(text='已经决定吃火锅', quote='决定吃火锅', kind='preference', basis='reported')], [])
        self.assertEqual([], self.store.memories()['items'])
        self.assertEqual('proposed_only', self.organize()['action_status'])
        self.assertFalse((Path(self.temporary.name)/'results').exists())
    def test_forget_receipt_retry_does_not_resurrect_fact(self):
        self.organize(); memory=self.store.memories()['items'][0]; op=str(uuid.uuid4())
        receipt=self.store.forget(memory['id'],op,memory['revision'])
        self.assertEqual(receipt,self.store.forget(memory['id'],op,memory['revision']))
        self.assertIsNone(self.store.list_sources()['items'][0]['summary'])
        with self.assertRaises(Conflict): self.organize()
        item=self.store.memories()['items'][0]
        self.assertEqual('forgotten', item['status']); self.assertEqual('',item['text'])
    def test_snapshot_pagination_detects_concurrent_change(self):
        self.organize(); revision=self.store.memories()['revision']; self.organize()
        with self.assertRaises(Conflict): self.store.memories(expected_revision=revision)
    def test_artifact_is_real_and_requires_current_source(self):
        value=self.store.write_result(self.receipt['source_id'],self.receipt['source_revision'],'给小林的方案','需要在周五发出。')
        self.assertTrue(Path(value['path']).is_file())
        self.assertEqual(value['sha256'],digest(Path(value['path']).read_text()))

    def test_multi_window_source_splits_by_gap_and_attaches_recording_summary(self):
        import recording_summary
        spans = [
            dict(id=str(uuid.uuid4()), text='第一段讨论晚上发布安排与回归测试验证计划。', recorded_at=1000),
            dict(id=str(uuid.uuid4()), text='补充确认了监控告警阈值。', recorded_at=1120),
            dict(id=str(uuid.uuid4()), text='第二天上午讨论客户反馈与移动端同步体验优化。', recorded_at=90_000),
        ]
        payload = copy.deepcopy(self.payload)
        payload.update(version=2, spans=spans, text_sha256=digest('\n'.join(s['text'] for s in spans)))
        receipt = self.store.sync_source(payload)
        items = self.store.list_sources(summarize=True)['items']
        self.assertEqual(1, len(items))
        windows = items[0]['windows']
        self.assertEqual(2, len(windows))
        self.assertEqual(1000, windows[0]['recorded_at'])
        self.assertEqual(1120, windows[0]['end_at'])
        self.assertEqual(90_000, windows[1]['recorded_at'])
        # Auto-background summaries process newest settled windows first, then earlier windows.
        newest_job = recording_summary.next_job(self.store)
        self.assertIsNotNone(newest_job)
        recording_summary.accept_result(self.store, newest_job, 'ICON: laptopcomputer\n总结：梳理客户反馈与移动端同步体验优化。')
        older_job = recording_summary.next_job(self.store)
        self.assertIsNotNone(older_job)
        recording_summary.accept_result(self.store, older_job, '总结：确认晚上发布安排与告警阈值。')
        refreshed_item = self.store.list_sources()['items'][0]
        refreshed = refreshed_item['windows']
        self.assertEqual('总结：确认晚上发布安排与告警阈值。', refreshed[0]['summary'])
        self.assertNotIn('summary_icon', refreshed[0])
        self.assertEqual('总结：梳理客户反馈与移动端同步体验优化。', refreshed[1]['summary'])
        self.assertEqual('laptopcomputer', refreshed[1]['summary_icon'])
        self.assertEqual('laptopcomputer', refreshed_item['summary_icon'])
        page = self.store.read_source(receipt['source_id'], receipt['source_revision'], refreshed[0]['offset'], refreshed[0]['end'] - refreshed[0]['offset'])
        self.assertEqual([spans[0]['text'], spans[1]['text']], [s['text'] for s in page['spans']])

    def test_natural_dates_and_reading_boundary_are_independent(self):
        import datetime as dt, json
        zone = dt.timezone(dt.timedelta(hours=8))
        times = [dt.datetime(2026, 11, day, hour, minute, tzinfo=zone).timestamp()
                 for day, hour, minute in [(15, 23, 59), (16, 0, 1), (16, 7, 59), (16, 8, 0)]]
        spans = [dict(id=str(uuid.uuid4()), text=f'这是第 {i} 段，边界内容不能丢失。', recorded_at=at,
                      timezone_offset=28800) for i, at in enumerate(times)]
        payload = copy.deepcopy(self.payload)
        payload.update(version=3, spans=spans, text_sha256=digest('\n'.join(s['text'] for s in spans)))
        self.store.sync_source(payload)
        windows = self.store.list_sources()['items'][0]['windows']
        self.assertEqual(['2026-11-15', '2026-11-16', '2026-11-16', '2026-11-16'], [w['natural_day'] for w in windows])
        self.assertEqual(times, [w['recorded_at'] for w in windows])
        legacy = Path(self.temporary.name) / 'runtime/day-boundary.json'
        legacy.parent.mkdir(exist_ok=True)
        legacy.write_text('{"day_start_hour": 23}')
        self.assertEqual(windows, self.store.list_sources()['items'][0]['windows'])
        (legacy.parent / 'transcript-reading.json').write_text('{"early_transcript_hour": 0}')
        unfolded = self.store.list_sources()['items'][0]['windows']
        self.assertEqual(3, len(unfolded))
        self.assertEqual(times[-1], unfolded[-1]['end_at'])
        self.assertEqual('{"day_start_hour": 23}', legacy.read_text())

    def test_clock_evidence_enriches_same_revision_and_survives_old_clients(self):
        self.store.list_sources()  # Warm the old, unzoned projection first.
        payload = copy.deepcopy(self.payload)
        payload['spans'][0].update(timezone_offset=-18000, end_at=payload['spans'][0]['recorded_at'] + 30)
        self.store.sync_source(payload)
        projected = self.store.list_sources()['items'][0]['windows'][0]
        self.assertEqual(-18000, projected['timezone_offset'])
        detail = self.store.read_source(projected['source_id'])
        self.assertEqual(-18000, detail['spans'][0]['timezone_offset'])
        self.assertEqual(payload['spans'][0]['end_at'], detail['spans'][0]['end_at'])
        # An old client may omit enrichment; it must not erase evidence or reject identical text.
        self.store.sync_source(copy.deepcopy(self.payload))
        self.assertEqual(-18000, self.store.list_sources()['items'][0]['windows'][0]['timezone_offset'])
        payload['spans'][0]['timezone_offset'] = 28800
        with self.assertRaises(Conflict): self.store.sync_source(payload)

    def test_warm_cache_clock_enrichment_matches_read_and_both_window_builders(self):
        import datetime as dt
        from unittest.mock import patch
        for version, (hour, minute, second, days) in enumerate([(17, 0, 0, ['2026-11-16']),
                (15, 59, 59, ['2026-11-15', '2026-11-16'])], start=2):
            with self.subTest(clock=(hour, minute, second)):
                payload = copy.deepcopy(self.payload)
                payload['version'] = version
                at = dt.datetime(2026, 11, 15, hour, minute, second, tzinfo=dt.timezone.utc).timestamp()
                payload['spans'][0]['recorded_at'] = at
                if minute == 59:
                    payload['spans'].append(dict(id=str(uuid.uuid4()), recorded_at=at + 2, text='午夜后的下一句话'))
                    payload['text_sha256'] = digest('\n'.join(s['text'] for s in payload['spans']))
                receipt = self.store.sync_source(payload)
                old = self.store.list_sources()['items'][0]['windows']
                self.assertEqual(dt.datetime.fromtimestamp(at).date().isoformat(), old[0]['natural_day'])
                self.assertEqual('local_timezone', old[0]['date_evidence'])
                for span in payload['spans']:
                    span.update(timezone_offset=28800, end_at=span['recorded_at'] + 2)
                # Wall-clock rollback must not make the old cache entry valid.
                with patch('context_store.time.time', return_value=1):
                    enriched = self.store.sync_source(payload)
                self.assertEqual(receipt['source_revision'], enriched['source_revision'])
                self.assertNotEqual(receipt['revision'], enriched['revision'])
                reopened = ContextStore(self.temporary.name)
                try:
                    listed = reopened.list_sources()['items'][0]['windows']
                    detail = reopened.read_source(receipt['source_id'], receipt['source_revision'])
                    built = reopened.build_windows(receipt['source_id'], receipt['source_revision'],
                                                   payload, False, {}, set())
                finally:
                    reopened.close()
                self.assertEqual(days, [w['natural_day'] for w in listed])
                self.assertEqual(listed, built)
                self.assertEqual(28800, detail['spans'][0]['timezone_offset'])
                self.assertEqual(at + 2, detail['spans'][0]['end_at'])
                self.assertEqual(listed, self.store.list_sources()['items'][0]['windows'])

    def test_desktop_reading_preference_is_read_from_runtime_beside_context(self):
        from context_store import read_early_transcript_hour
        root = Path(self.temporary.name)
        (root / 'runtime').mkdir(exist_ok=True)
        (root / 'runtime/transcript-reading.json').write_text('{"early_transcript_hour": 0}')
        self.assertEqual(0, read_early_transcript_hour(root / 'context'))

    def test_source_crossing_midnight_preserves_full_interval_without_repeating_text(self):
        import datetime as dt
        from context_store import natural_groups
        start = dt.datetime(2026, 11, 16, 23, 59, 59, tzinfo=dt.timezone.utc).timestamp()
        span = dict(id=str(uuid.uuid4()), text='跨午夜仍是同一句话', recorded_at=start, end_at=start + 2, timezone_offset=0)
        groups = natural_groups([span], 8)
        self.assertEqual(['2026-11-16'], [g['natural_day'] for g in groups])
        self.assertEqual([span['text']], [text for g in groups for text in g['texts']])
        self.assertEqual(start + 2, groups[0]['end_at'])
        self.assertEqual(0, groups[0]['offset'])
        self.assertEqual(len(span['text']), groups[0]['end'])

    def test_one_conversation_across_eight_is_not_folded_as_one_early_window(self):
        import datetime as dt
        from context_store import natural_groups
        start = dt.datetime(2026, 11, 16, 7, 59, tzinfo=dt.timezone.utc).timestamp()
        spans = [dict(id=str(uuid.uuid4()), text=text, recorded_at=start + offset, timezone_offset=0)
                 for text, offset in [('七点五十九的原文', 0), ('八点零一的原文', 120)]]
        folded = natural_groups(spans, 8)
        self.assertEqual([True, False], [g['key'][2] for g in folded])
        self.assertEqual([0, len(spans[0]['text']) + 1], [g['offset'] for g in folded])
        self.assertEqual(1, len(natural_groups(spans, 0)))

    def test_recorded_offsets_cover_dst_and_missing_evidence_is_explicit(self):
        from context_store import natural_groups, source_clock
        import datetime as dt
        spans = [dict(id=str(uuid.uuid4()), text='夏令时回拨两次一点半', recorded_at=1793511000 + i * 3600,
                      timezone_offset=offset) for i, offset in enumerate([-14400, -18000])]
        groups = natural_groups(spans, 8)
        self.assertEqual([-14400, -18000], [g['timezone_offset'] for g in groups])
        self.assertEqual(groups[0]['natural_day'], groups[1]['natural_day'])
        self.assertEqual(['01:30', '01:30'], [dt.datetime.fromtimestamp(sp['recorded_at'], source_clock(sp)[0]).strftime('%H:%M') for sp in spans])
        del spans[0]['timezone_offset']
        self.assertEqual('local_timezone', natural_groups(spans[:1], 8)[0]['date_evidence'])

    def test_legacy_local_projection_updates_warm_cache_without_changing_source(self):
        import datetime as dt
        payload = copy.deepcopy(self.payload)
        payload['version'] += 1
        start = dt.datetime(2026, 11, 15, 23, 59, tzinfo=dt.timezone(dt.timedelta(hours=8))).timestamp()
        payload['spans'] = [dict(id=str(uuid.uuid4()), recorded_at=start + delta, text=text)
                            for delta, text in [(0, '午夜前的原文'), (120, '午夜后的原文')]]
        payload['text_sha256'] = digest('\n'.join(s['text'] for s in payload['spans']))
        receipt = self.store.sync_source(payload)
        before = self.store.db.execute('SELECT payload FROM sources WHERE id=?', (receipt['source_id'],)).fetchone()[0]
        for zone, days, offsets in [('Asia/Shanghai', ['2026-11-15', '2026-11-16'], [28800, 28800]),
                                   ('America/New_York', ['2026-11-15'], [-18000])]:
            with local_timezone(zone):
                listed = self.store.list_sources()['items'][0]['windows']
                built = self.store.build_windows(receipt['source_id'], receipt['source_revision'], payload, False, {}, set())
                self.assertEqual(listed, built)
                self.assertEqual(days, [w['natural_day'] for w in listed])
                self.assertEqual(offsets, [w['timezone_offset'] for w in listed])
                self.assertTrue(all(w['date_evidence'] == 'local_timezone' for w in listed))
        self.assertEqual(before, self.store.db.execute('SELECT payload FROM sources WHERE id=?', (receipt['source_id'],)).fetchone()[0])

    def test_legacy_local_clock_resolves_dst_at_recording_time(self):
        import datetime as dt
        from context_store import source_clock
        with local_timezone('America/New_York'):
            for month, expected in [(7, -14400), (11, -18000)]:
                span = dict(recorded_at=dt.datetime(2026, month, 15, 12, tzinfo=dt.timezone.utc).timestamp())
                zone, evidence = source_clock(span)
                self.assertEqual(expected, zone.utcoffset(None).total_seconds())
                self.assertEqual('local_timezone', evidence)
                span['timezone_offset'] = 0
                self.assertEqual((dt.timezone.utc, 'recorded_offset'), source_clock(span))

    def test_list_sources_metadata_only_updated_desc_ordering_and_pagination(self):
        # Create 3 sources whose UUIDs are in reverse order of update timestamp.
        lib_id = str(uuid.uuid4())
        sessions = [
            ('ffffffff-0000-4000-8000-000000000001', 'oldest updated'),
            ('55555555-0000-4000-8000-000000000002', 'middle updated'),
            ('00000001-0000-4000-8000-000000000003', 'newest updated'),
        ]
        created_ids = []
        for idx, (sess_id, txt) in enumerate(sessions):
            p = copy.deepcopy(self.payload)
            p['library_id'] = lib_id
            p['session_id'] = sess_id
            p['spans'] = [dict(id=str(uuid.uuid4()), recorded_at=1796000000 + idx * 60, text=txt, timezone_offset=28800)]
            p['text_sha256'] = digest(txt)
            r = self.store.sync_source(p)
            created_ids.append(r['source_id'])
            self.store.db.execute('UPDATE sources SET updated=? WHERE id=?', (2_000_000_000.0 + idx * 10.0, r['source_id']))
        self.store.db.commit()

        page1 = self.store.list_sources(limit=2, metadata_only=True, order='updated_desc')
        self.assertEqual([created_ids[2], created_ids[1]], [i['id'] for i in page1['items']])
        self.assertIsNone(page1['items'][0]['windows'])
        self.assertIsNone(page1['items'][0]['preview'])
        self.assertIsNotNone(page1['next_cursor'])
        self.assertIn('|', page1['next_cursor'])

        page2 = self.store.list_sources(after=page1['next_cursor'], limit=2, metadata_only=True, order='updated_desc')
        self.assertEqual([created_ids[0]], [i['id'] for i in page2['items'][:1]])

    def test_read_source_compact_strips_redundant_fields_preserving_spans_and_pagination(self):
        full = self.store.read_source(self.receipt['source_id'], self.receipt['source_revision'], offset=0, limit=12_000, compact=False)
        compact = self.store.read_source(self.receipt['source_id'], self.receipt['source_revision'], offset=0, limit=12_000, compact=True)
        self.assertEqual('', compact['text'])
        self.assertEqual([], compact['location_context'])
        self.assertEqual(full['total_characters'], compact['total_characters'])
        self.assertEqual(full['next_offset'], compact['next_offset'])
        self.assertEqual(len(full['spans']), len(compact['spans']))
        self.assertEqual(full['spans'][0]['text'], compact['spans'][0]['text'])
        self.assertEqual(full['spans'][0]['id'], compact['spans'][0]['id'])
        self.assertIn('citation_url', full['spans'][0])
        self.assertNotIn('citation_url', compact['spans'][0])

    def test_list_sources_replaces_stale_skeleton_cache_and_handles_summary_extract(self):
        import context_store

        lib_id = str(uuid.uuid4())
        sess_id = str(uuid.uuid4())
        base_payload = dict(
            library_id=lib_id,
            session_id=sess_id,
            device_id=str(uuid.uuid4()),
            generation=0,
            version=1,
            deleted=False,
            recorded_at=1796000000,
            spans=[dict(id=str(uuid.uuid4()), recorded_at=1796000000, text='初始录音文本' * 20, timezone_offset=28800)],
        )
        base_payload['text_sha256'] = digest(base_payload['spans'][0]['text'])
        self.store.sync_source(base_payload)

        # Insert one valid done summary and one malformed-JSON done summary to verify SQLite extraction safety.
        good_id = str(uuid.uuid4())
        bad_id = str(uuid.uuid4())
        good_fp = digest('summary-good')
        bad_fp = digest('summary-bad')
        self.store.db.execute(
            "INSERT INTO recording_summaries(id,fingerprint,input,state,parts,result,finished) VALUES(?,?,?,'done','[]',?,?)",
            (good_id, good_fp, json.dumps({'library_id': lib_id, 'window_id': '1796000000-28800', 'text': 'X' * 4000}), '整理好的摘要', 1796000100.0),
        )
        self.store.db.execute(
            "INSERT INTO recording_summaries(id,fingerprint,input,state,parts,result,finished) VALUES(?,?,?,'done','[]',?,?)",
            (bad_id, bad_fp, '{not-valid-json', '损坏输入摘要', 1796000101.0),
        )
        self.store.db.commit()

        self.store.list_sources(limit=50)
        db_id = self.store._db_id
        self.assertIsNotNone(db_id)

        def _count_db_skeletons():
            return sum(1 for k in context_store._SOURCE_SKELETON_CACHE if k[:3] == db_id)

        initial_count = _count_db_skeletons()
        self.assertEqual(2, initial_count)

        # Repeatedly update the same live recording source; cache must replace in-place rather than grow unboundedly.
        for version in range(2, 12):
            updated = copy.deepcopy(base_payload)
            updated['version'] = version
            updated['spans'].append(
                dict(id=str(uuid.uuid4()), recorded_at=1796000000 + version * 10, text=f'第{version}句新增转写', timezone_offset=28800)
            )
            updated['text_sha256'] = digest('\n'.join(s['text'] for s in updated['spans']))
            self.store.sync_source(updated)
            listing = self.store.list_sources(limit=50)
            self.assertEqual(2, len(listing['items']))

        self.assertEqual(
            initial_count,
            _count_db_skeletons(),
            "Expected _SOURCE_SKELETON_CACHE to overwrite stale revisions per source instead of leaking old keys",
        )

        done_by_fp, _ = self.store._load_summary_index()
        self.assertEqual('整理好的摘要', done_by_fp.get(good_fp))
        self.assertEqual('损坏输入摘要', done_by_fp.get(bad_fp))

    def test_compact_source_snapshot_pinning_and_higher_limit(self):
        # 1. compact=True allows limit up to 120_000 while compact=False stays capped at 24_000.
        big_spans = [
            dict(id=str(uuid.uuid4()), recorded_at=1796001000 + i * 10, text=f'第{i:03d}段：' + ('甲' * 150), timezone_offset=28800)
            for i in range(200)
        ]
        p1 = copy.deepcopy(self.payload)
        p1.update(
            version=2,
            transcribed_on_mac=True,
            spans=big_spans,
            text_sha256=digest('\n'.join(s['text'] for s in big_spans)),
        )
        r1 = self.store.sync_source(p1)
        sid = r1['source_id']
        rev1 = r1['source_revision']

        with self.assertRaises(ValueError):
            self.store.read_source(sid, rev1, offset=0, limit=25_000, compact=False)
        full_compact = self.store.read_source(sid, rev1, offset=0, limit=96_000, compact=True)
        self.assertFalse(full_compact['truncated'])
        self.assertEqual(len(big_spans), len(full_compact['spans']))

        # 2. Mid-pagination snapshot pinning survives sync_source across distinct ContextStore instances
        #    for BOTH compact and full-text reads (matching context_server.py's per-request ContextStore).
        reader1 = ContextStore(self.store.directory)
        try:
            page1 = reader1.read_source(sid, rev1, offset=0, limit=16_000, compact=True)
            full_page1 = reader1.read_source(sid, rev1, offset=0, limit=16_000, compact=False)
        finally:
            reader1.close()
        self.assertTrue(page1['truncated'])
        self.assertTrue(full_page1['truncated'])
        next_off = page1['next_offset']
        full_next_off = full_page1['next_offset']

        p2 = copy.deepcopy(p1)
        p2['version'] = 3
        p2['spans'] = list(p1['spans']) + [
            dict(id=str(uuid.uuid4()), recorded_at=1796005000, text='最新追加转写内容', timezone_offset=28800)
        ]
        p2['text_sha256'] = digest('\n'.join(s['text'] for s in p2['spans']))
        writer2 = ContextStore(self.store.directory)
        try:
            r2 = writer2.sync_source(p2)
        finally:
            writer2.close()
        rev2 = r2['source_revision']
        self.assertNotEqual(rev1, rev2)

        # Both compact and full-text readers continuing rev1 get the pinned snapshot cleanly (no 409 livelock),
        # while an unknown revision STILL raises Conflict.
        reader2 = ContextStore(self.store.directory)
        try:
            page2 = reader2.read_source(sid, rev1, offset=next_off, limit=96_000, compact=True)
            self.assertEqual(rev1, page2['source_revision'])
            self.assertFalse(page2['truncated'])
            all_ids = {sp['id'] for sp in page1['spans']} | {sp['id'] for sp in page2['spans']}
            self.assertEqual({sp['id'] for sp in big_spans}, all_ids)

            full_pieces = [full_page1['text']]
            full_span_ids = {sp['id'] for sp in full_page1['spans']}
            cur_off = full_next_off
            while cur_off is not None:
                fp = reader2.read_source(sid, rev1, offset=cur_off, limit=16_000, compact=False)
                self.assertEqual(rev1, fp['source_revision'])
                full_pieces.append(fp['text'])
                for sp in fp['spans']:
                    self.assertIn('citation_url', sp)
                    full_span_ids.add(sp['id'])
                cur_off = fp['next_offset']
            self.assertEqual('\n'.join(sp['text'] for sp in big_spans), ''.join(full_pieces))
            self.assertEqual({sp['id'] for sp in big_spans}, full_span_ids)
            with self.assertRaises(Conflict):
                reader2.read_source(sid, '0:999:missing:0', offset=0, limit=12_000, compact=False)
        finally:
            reader2.close()

        # 3. exclude_speaker AND subsequent refresh_mac_source_speakers MUST purge pinned snapshots
        #    so mutated speaker prefixes never cause shifted offsets or HTTP 400 on stale revisions.
        p3 = copy.deepcopy(p2)
        p3['version'] = 4
        p3['spans'][0] = dict(p3['spans'][0], speaker='张三', text='[张三] ' + p3['spans'][0]['text'])
        p3['text_sha256'] = digest('\n'.join(s['text'] for s in p3['spans']))
        r3 = self.store.sync_source(p3)
        self.assertEqual(rev2, self.store.read_source(sid, rev2, offset=0, limit=16_000, compact=True)['source_revision'])
        self.assertEqual(rev2, self.store.read_source(sid, rev2, offset=0, limit=16_000, compact=False)['source_revision'])
        self.store.exclude_speaker('张三', source_id=sid, span_ids=[p3['spans'][0]['id']])
        with self.assertRaises(Conflict):
            self.store.read_source(sid, rev2, offset=0, limit=16_000, compact=True)
        with self.assertRaises(Conflict):
            self.store.read_source(sid, rev2, offset=0, limit=16_000, compact=False)
        # Materializing speaker exclusions via refresh_mac_source_speakers must NOT re-pin r3.
        refreshed_n = self.store.refresh_mac_source_speakers([sid])
        self.assertEqual(1, refreshed_n)
        with self.assertRaises(Conflict):
            self.store.read_source(sid, r3['source_revision'], offset=0, limit=16_000, compact=True)
        with self.assertRaises(Conflict):
            self.store.read_source(sid, r3['source_revision'], offset=0, limit=16_000, compact=False)
        # Current materialized revision is still cleanly readable.
        live_after_refresh = self.store.source(sid)['revision']
        self.assertEqual(live_after_refresh, self.store.read_source(sid, live_after_refresh, offset=0, limit=16_000, compact=True)['source_revision'])
        self.assertEqual(live_after_refresh, self.store.read_source(sid, live_after_refresh, offset=0, limit=16_000, compact=False)['source_revision'])

        # 4. Generation replacement or deletion rejects stale pinned snapshots for both compact and full reads.
        p4 = copy.deepcopy(p3)
        p4['generation'] = 2
        p4['version'] = 1
        p4['spans'] = [dict(id=str(uuid.uuid4()), recorded_at=1796009000, text='新世代录音', timezone_offset=28800)]
        p4['text_sha256'] = digest(p4['spans'][0]['text'])
        r4 = self.store.sync_source(p4)
        with self.assertRaises(Conflict):
            self.store.read_source(sid, live_after_refresh, offset=0, limit=16_000, compact=True)
        with self.assertRaises(Conflict):
            self.store.read_source(sid, live_after_refresh, offset=0, limit=16_000, compact=False)
        tombstone = copy.deepcopy(p4)
        tombstone.update(generation=3, version=0, deleted=True, spans=[], text_sha256=digest(''))
        self.store.sync_source(tombstone)
        with self.assertRaises(Conflict):
            self.store.read_source(sid, r4['source_revision'], offset=0, limit=16_000, compact=True)
        with self.assertRaises(Conflict):
            self.store.read_source(sid, r4['source_revision'], offset=0, limit=16_000, compact=False)

    def test_source_delta_incremental_relabel_delete_generation_and_index_plan(self):
        s1 = dict(id=str(uuid.uuid4()), recorded_at=1796001000, end_at=1796001004, text='第一句', timezone_offset=28800)
        s2 = dict(id=str(uuid.uuid4()), recorded_at=1796001010, end_at=1796001014, text='第二句', timezone_offset=28800)
        p1 = copy.deepcopy(self.payload)
        p1.update(version=2, transcribed_on_mac=True, spans=[s1, s2], text_sha256=digest('\n'.join(s['text'] for s in (s1, s2))))
        r1 = self.store.sync_source(p1)
        sid = r1['source_id']

        # 1. Bootstrap from after_seq=0 returns all live spans.
        d1 = self.store.read_source_delta(sid, after_seq=0, expected_generation=None, limit=200)
        self.assertEqual([sp['id'] for sp in d1['spans']], [s1['id'], s2['id']])
        self.assertEqual(d1['deleted_span_ids'], [])
        self.assertFalse(d1['has_more'])
        self.assertFalse(d1['reset_required'])
        self.assertEqual(d1['generation'], 0)
        self.assertEqual(d1['version'], 2)
        seq = d1['next_seq']
        # setUp created v1 with 1 span (seq 1); p1 replaced it with s1 (2), s2 (3) and deleted v1 span (4).
        self.assertEqual(seq, 4)

        # 2. Append 2 spans -> delta returns ONLY the 2 newly appended spans.
        s3 = dict(id=str(uuid.uuid4()), recorded_at=1796001020, end_at=1796001024, text='第三句', timezone_offset=28800)
        s4 = dict(id=str(uuid.uuid4()), recorded_at=1796001030, end_at=1796001034, text='第四句', timezone_offset=28800)
        p2 = copy.deepcopy(p1)
        p2.update(version=3, spans=[s1, s2, s3, s4], text_sha256=digest('\n'.join(s['text'] for s in (s1, s2, s3, s4))))
        self.store.sync_source(p2)
        d2 = self.store.read_source_delta(sid, after_seq=seq, expected_generation=0, limit=200)
        self.assertEqual([sp['id'] for sp in d2['spans']], [s3['id'], s4['id']])
        self.assertEqual(d2['deleted_span_ids'], [])
        self.assertFalse(d2['has_more'])
        self.assertFalse(d2['reset_required'])
        seq = d2['next_seq']

        # 3. Out-of-order earlier backfill span -> returns ONLY that 1 span.
        s0 = dict(id=str(uuid.uuid4()), recorded_at=1796000990, end_at=1796000994, text='补传的更早一句', timezone_offset=28800)
        p3 = copy.deepcopy(p2)
        p3.update(version=4, spans=[s0, s1, s2, s3, s4], text_sha256=digest('\n'.join(s['text'] for s in (s0, s1, s2, s3, s4))))
        self.store.sync_source(p3)
        d3 = self.store.read_source_delta(sid, after_seq=seq, expected_generation=0, limit=200)
        self.assertEqual([sp['id'] for sp in d3['spans']], [s0['id']])
        seq = d3['next_seq']

        # 4. Speaker relabel on s2 + deletion of s1 + replacement s1b -> ONLY changed/deleted spans returned.
        s2_labeled = dict(s2, speaker='张三', text='[张三] 第二句')
        s1b = dict(id=str(uuid.uuid4()), recorded_at=1796001001, end_at=1796001005, text='重转的第一句', timezone_offset=28800)
        p4 = copy.deepcopy(p3)
        p4.update(version=5, spans=[s0, s1b, s2_labeled, s3, s4],
                  text_sha256=digest('\n'.join(s['text'] for s in (s0, s1b, s2_labeled, s3, s4))))
        self.store.sync_source(p4)
        d4 = self.store.read_source_delta(sid, after_seq=seq, expected_generation=0, limit=200)
        self.assertEqual({sp['id'] for sp in d4['spans']}, {s1b['id'], s2['id']})
        self.assertEqual(d4['deleted_span_ids'], [s1['id']])
        seq = d4['next_seq']

        # 5. exclude_speaker triggers override_sig re-sync lazily AND refresh_mac_source_speakers stays in sync.
        self.store.exclude_speaker('张三', source_id=sid, span_ids=[s2['id']])
        d5 = self.store.read_source_delta(sid, after_seq=seq, expected_generation=0, limit=200)
        self.assertEqual([sp['id'] for sp in d5['spans']], [s2['id']])
        self.assertNotIn('speaker', d5['spans'][0])
        seq = d5['next_seq']
        self.store.refresh_mac_source_speakers([sid])
        d5_after = self.store.read_source_delta(sid, after_seq=seq, expected_generation=0, limit=200)
        self.assertEqual(d5_after['spans'], [])
        self.assertEqual(d5_after['deleted_span_ids'], [])

        # 6. Paginated catch-up with concurrent append mid-pagination (zero 409, zero skips/duplicates)
        #    and after_seq=0 skips historical tombstones while advancing next_seq >= max_seq.
        pg1 = self.store.read_source_delta(sid, after_seq=0, expected_generation=0, limit=2)
        self.assertTrue(pg1['has_more'])
        self.assertEqual(pg1['deleted_span_ids'], [])
        s5 = dict(id=str(uuid.uuid4()), recorded_at=1796001040, end_at=1796001044, text='分页中途追加', timezone_offset=28800)
        p5 = copy.deepcopy(p4)
        p5['spans'] = list(p4['spans']) + [s5]
        p5['version'] = 7
        p5['text_sha256'] = digest('\n'.join(s['text'] for s in p5['spans']))
        self.store.sync_source(p5)
        collected = {sp['id']: sp for sp in pg1['spans']}
        cur = pg1['next_seq']
        while True:
            pg = self.store.read_source_delta(sid, after_seq=cur, expected_generation=0, limit=2)
            for sp in pg['spans']:
                collected[sp['id']] = sp
            for rem in pg['deleted_span_ids']:
                collected.pop(rem, None)
            cur = pg['next_seq']
            if not pg['has_more']:
                break
        self.assertEqual(set(collected.keys()), {s0['id'], s1b['id'], s2['id'], s3['id'], s4['id'], s5['id']})
        # Fresh bootstrap after trailing tombstone still advances next_seq >= max_seq.
        p6 = copy.deepcopy(p5)
        p6['version'] = 8
        p6['spans'] = [sp for sp in p5['spans'] if sp['id'] != s5['id']]
        p6['text_sha256'] = digest('\n'.join(s['text'] for s in p6['spans']))
        self.store.sync_source(p6)
        fresh = self.store.read_source_delta(sid, after_seq=0, expected_generation=0, limit=200)
        self.assertEqual(fresh['deleted_span_ids'], [])
        self.assertNotIn(s5['id'], {sp['id'] for sp in fresh['spans']})
        followup = self.store.read_source_delta(sid, after_seq=fresh['next_seq'], expected_generation=0, limit=200)
        self.assertEqual(followup['spans'], [])
        self.assertEqual(followup['deleted_span_ids'], [])

        # 7. Generation bump & after_seq > max_seq both force reset_required=True.
        over = self.store.read_source_delta(sid, after_seq=fresh['next_seq'] + 99, expected_generation=0, limit=200)
        self.assertTrue(over['reset_required'])
        self.assertEqual(over['after_seq'], 0)
        s_new = dict(id=str(uuid.uuid4()), recorded_at=1796002000, end_at=1796002004, text='新世代', timezone_offset=28800)
        p_gen = copy.deepcopy(p6)
        p_gen.update(generation=2, version=1, spans=[s_new], text_sha256=digest(s_new['text']))
        self.store.sync_source(p_gen)
        d_gen = self.store.read_source_delta(sid, after_seq=fresh['next_seq'], expected_generation=0, limit=200)
        self.assertTrue(d_gen['reset_required'])
        self.assertEqual(d_gen['generation'], 2)
        self.assertEqual([sp['id'] for sp in d_gen['spans']], [s_new['id']])

        # 8. EXPLAIN QUERY PLAN verifies source_spans_delta index is used with no TEMP B-TREE / full scan.
        plan = '\n'.join(
            str(r[3]) for r in self.store.db.execute(
                """EXPLAIN QUERY PLAN
                   SELECT span_id, sync_seq, deleted, payload
                   FROM source_spans
                   WHERE source_id=? AND generation=? AND sync_seq>?
                   ORDER BY sync_seq ASC LIMIT ?""",
                (sid, 2, 0, 201),
            ).fetchall()
        )
        self.assertIn('USING INDEX source_spans_delta', plan)
        self.assertNotIn('TEMP B-TREE', plan)
        self.assertNotIn('SCAN source_spans', plan)

        # 9. Access/RTC route allowlist permits /context/v1/source/delta.
        sys.path.insert(0, str(ROOT / 'Apps/MacApp/Access'))
        import rtc_transport
        self.assertIsNotNone(rtc_transport.permitted_route('GET', f'/context/v1/source/delta?source_id={sid}&after_seq=0&limit=200'))

    def test_source_delta_atomic_wal_snapshot_override_sig_and_speaker_refresh_parity(self):
        s1 = dict(id=str(uuid.uuid4()), recorded_at=1796011000, end_at=1796011004, text='第一句', timezone_offset=28800)
        s2 = dict(id=str(uuid.uuid4()), recorded_at=1796011010, end_at=1796011014, text='第二句', timezone_offset=28800)
        p1 = copy.deepcopy(self.payload)
        p1.update(version=2, transcribed_on_mac=True, spans=[s1, s2], text_sha256=digest('\n'.join(s['text'] for s in (s1, s2))))
        r1 = self.store.sync_source(p1)
        sid = r1['source_id']

        # 1. Mixed-case duplicate span_id is rejected cleanly in sync_source.
        dup = copy.deepcopy(p1)
        dup['version'] = 3
        dup['spans'] = [s1, dict(s2, id=s1['id'].upper())]
        dup['text_sha256'] = digest('\n'.join(s['text'] for s in dup['spans']))
        with self.assertRaises(ValueError):
            self.store.sync_source(dup)

        # 2. span_speaker_overrides + refresh_mac_source_speakers + exclude_speaker + in-place exclusion UPDATE
        #    MUST match read_source(compact=True) on all client-visible fields with zero spurious delta churn.
        self.store.db.execute(
            "INSERT INTO span_speaker_overrides(source_id, span_id, speaker, is_owner, reason, updated_at) VALUES(?,?,?,?,?,?)",
            (sid, s1['id'], '张三', 0, 'test', 100.0),
        )
        self.store.db.execute(
            "INSERT INTO span_speaker_overrides(source_id, span_id, speaker, is_owner, reason, updated_at) VALUES(?,?,?,?,?,?)",
            (sid, s2['id'], '张三', 0, 'test', 100.0),
        )
        self.store.refresh_mac_source_speakers([sid])
        d_after_refresh = self.store.read_source_delta(sid, after_seq=0, expected_generation=0, limit=200)
        c_after_refresh = self.store.read_source(sid, offset=0, limit=24_000, compact=True)
        strip_internal = lambda sp: {k: v for k, v in sp.items() if k not in ('speaker_inferred_by_dream', 'speaker_attribution_excluded')}
        self.assertEqual(d_after_refresh['spans'], [strip_internal(sp) for sp in c_after_refresh['spans']])

        # Exclude both spans, then narrow speaker_exclusions.span_ids in-place (same row id, same updated_at).
        excl = self.store.exclude_speaker('张三', source_id=sid, span_ids=[s1['id'], s2['id']])
        d_excl = self.store.read_source_delta(sid, after_seq=d_after_refresh['next_seq'], expected_generation=0, limit=200)
        self.assertEqual({sp['id'] for sp in d_excl['spans']}, {s1['id'], s2['id']})
        self.store.db.execute(
            "UPDATE speaker_exclusions SET span_ids=? WHERE id=?",
            (json.dumps([s2['id']]), excl['exclusion_id']),
        )
        d_narrow = self.store.read_source_delta(sid, after_seq=d_excl['next_seq'], expected_generation=0, limit=200)
        self.assertEqual([sp['id'] for sp in d_narrow['spans']], [s1['id']])
        self.assertEqual(d_narrow['spans'][0].get('speaker'), '张三')

        # 3. Deterministic WAL race test: concurrent writer bumps generation between state check and span query.
        #    Because read_source_delta uses a single BEGIN read snapshot, reader MUST see consistent gen=0 spans
        #    (never a torn empty response claiming stale revision complete).
        reader = ContextStore(self.store.directory)
        writer = ContextStore(self.store.directory)
        try:
            # Ensure ledger is warm at gen=0.
            warm = reader.read_source_delta(sid, after_seq=0, expected_generation=0, limit=200)
            self.assertEqual(len(warm['spans']), 2)
            injected = {'fired': False}

            def trace_cb(sql):
                if not injected['fired'] and 'FROM source_span_state' in sql:
                    injected['fired'] = True
                    s_new = dict(id=str(uuid.uuid4()), recorded_at=1796012000, end_at=1796012004, text='新世代', timezone_offset=28800)
                    pg = copy.deepcopy(p1)
                    pg.update(generation=2, version=1, spans=[s_new], text_sha256=digest(s_new['text']))
                    writer.sync_source(pg)

            reader.db.set_trace_callback(trace_cb)
            snap = reader.read_source_delta(sid, after_seq=0, expected_generation=0, limit=200)
            reader.db.set_trace_callback(None)
            self.assertTrue(injected['fired'])
            # Reader stayed on its atomic gen=0 snapshot and returned BOTH gen=0 spans (no silent drop!).
            self.assertEqual(snap['generation'], 0)
            self.assertEqual(len(snap['spans']), 2)
            # Subsequent read sees gen=2 with reset_required=True.
            after_gen = reader.read_source_delta(sid, after_seq=snap['next_seq'], expected_generation=0, limit=200)
            self.assertTrue(after_gen['reset_required'])
            self.assertEqual(after_gen['generation'], 2)
            self.assertEqual(len(after_gen['spans']), 1)
        finally:
            reader.close()
            writer.close()

    def test_http_v1_source_full_read_snapshot_pinning_and_409_boundaries(self):
        import urllib.error
        import urllib.parse
        import urllib.request
        from context_server import ContextService

        with tempfile.TemporaryDirectory() as tmp:
            data_dir = Path(tmp)
            api_key = 'test-secret-key'
            (data_dir / 'api-key').write_text(api_key, encoding='utf-8')
            service = ContextService(data_dir, {'data_url': 'http://127.0.0.1:0', 'workspace_id': str(uuid.uuid4())})
            service.threads[0].start()
            opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
            try:
                base_url = f'http://127.0.0.1:{service.server.server_port}'
                store = ContextStore(service.directory)
                try:
                    big_spans = [
                        dict(
                            id=str(uuid.uuid4()),
                            recorded_at=1796001000 + i * 10,
                            speaker='张三' if i == 0 else None,
                            text=('[张三] ' if i == 0 else '') + f'第{i:03d}段：' + ('乙' * 140),
                            timezone_offset=28800,
                        )
                        for i in range(150)
                    ]
                    for sp in big_spans:
                        if sp['speaker'] is None:
                            sp.pop('speaker')
                    p1 = dict(
                        library_id=str(uuid.uuid4()),
                        session_id=str(uuid.uuid4()),
                        device_id=str(uuid.uuid4()),
                        generation=0,
                        version=1,
                        deleted=False,
                        recorded_at=1796001000,
                        transcribed_on_mac=True,
                        acoustic_tags={'primary_scene': 'indoor_talk', 'tags': [{'label': 'Speech', 'score': 0.9}]},
                        spans=big_spans,
                        text_sha256=digest('\n'.join(sp['text'] for sp in big_spans)),
                    )
                    r1 = store.sync_source(p1)
                    sid, rev1 = r1['source_id'], r1['source_revision']

                    def get_source(revision, offset=0, limit=16_000):
                        qs = urllib.parse.urlencode({
                            'source_id': sid,
                            'revision': revision,
                            'offset': offset,
                            'limit': limit,
                        })
                        req = urllib.request.Request(
                            f'{base_url}/v1/source?{qs}',
                            headers={'Authorization': f'Bearer {api_key}'},
                        )
                        try:
                            with opener.open(req, timeout=5) as resp:
                                return resp.status, json.loads(resp.read().decode('utf-8'))
                        except urllib.error.HTTPError as err:
                            return err.code, json.loads(err.read().decode('utf-8'))

                    # 1. Read page 1 at rev1 over real HTTP.
                    code1, page1 = get_source(rev1, offset=0, limit=16_000)
                    self.assertEqual(200, code1)
                    self.assertEqual(rev1, page1['source_revision'])
                    self.assertTrue(page1['truncated'])
                    self.assertIsNotNone(page1['next_offset'])
                    self.assertIn('acoustic_tags', page1)
                    self.assertIn('event_windows', page1)
                    self.assertIn('location_context', page1)
                    self.assertTrue(all('citation_url' in sp for sp in page1['spans']))

                    # 2. Live sync advances rev1 -> rev2; continuing page 2 at rev1 over HTTP still gets 200.
                    p2 = copy.deepcopy(p1)
                    p2['version'] = 2
                    p2['spans'] = list(p1['spans']) + [
                        dict(id=str(uuid.uuid4()), recorded_at=1796005000, text='新增一句', timezone_offset=28800)
                    ]
                    p2['text_sha256'] = digest('\n'.join(sp['text'] for sp in p2['spans']))
                    store.sync_source(p2)

                    pieces = [page1['text']]
                    cur_off = page1['next_offset']
                    while cur_off is not None:
                        code_next, page_next = get_source(rev1, offset=cur_off, limit=16_000)
                        self.assertEqual(200, code_next)
                        self.assertEqual(rev1, page_next['source_revision'])
                        pieces.append(page_next['text'])
                        cur_off = page_next['next_offset']
                    self.assertEqual('\n'.join(sp['text'] for sp in big_spans), ''.join(pieces))

                    # 3. Unknown revision returns HTTP 409 revision_conflict.
                    code_bad, body_bad = get_source('0:999:missing:0', offset=0, limit=12_000)
                    self.assertEqual(409, code_bad)
                    self.assertEqual('revision_conflict', body_bad['error']['code'])

                    # 4. Speaker exclusion purges pinned snapshot -> rev1 now returns HTTP 409 revision_conflict.
                    store.exclude_speaker('张三', source_id=sid, span_ids=[big_spans[0]['id']])
                    code_purged, body_purged = get_source(rev1, offset=0, limit=16_000)
                    self.assertEqual(409, code_purged)
                    self.assertEqual('revision_conflict', body_purged['error']['code'])
                finally:
                    store.close()
            finally:
                service.close()

if __name__=='__main__': unittest.main()

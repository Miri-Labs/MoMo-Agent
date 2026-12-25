import base64
import json
from pathlib import Path
import sys
import tempfile
import unittest
from zipfile import ZipFile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'Apps/MacApp/Runtime'))
from conversation_store import ProductStore, collect_deliverable_attachments, strip_delivery_directives


class DeliverableAttachmentTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name) / 'workspace'
        self.ticket = self.root / 'ticket'
        self.ticket.mkdir(parents=True)

    def file(self, name, contents):
        path = self.ticket / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(contents)
        return path

    def collect(self, text, **options):
        return collect_deliverable_attachments(text, allowed_roots=[self.root], extra_dirs=[self.ticket], **options)

    def test_explicit_media_and_office_files_preserve_original_bytes(self):
        types = {
            '研究 封面.WEBP': ('image', 'image/webp'),
            '动画.gif': ('image', 'image/gif'),
            'photo.heic': ('image', 'image/heic'),
            '手稿.PDF': ('document', 'application/pdf'),
            'report.docx': ('document', 'application/vnd.openxmlformats-officedocument.wordprocessingml.document'),
            'numbers.xlsx': ('document', 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'),
            'slides.pptx': ('document', 'application/vnd.openxmlformats-officedocument.presentationml.presentation'),
            'sources.zip': ('document', 'application/zip'),
            'episode.mp3': ('document', 'audio/mpeg'),
            'demo.mp4': ('document', 'video/mp4'),
        }
        for name, (kind, mime) in types.items():
            with self.subTest(name=name):
                payload = b'\x00\xff' + name.encode()
                self.file(name, payload)
                [item] = self.collect(f'附件：[下载](<{name}>)')
                self.assertEqual((item['name'], item['kind'], item['media_type']), (name, kind, mime))
                self.assertEqual(item['byte_count'], len(payload))
                self.assertEqual(base64.b64decode(item['data'], validate=True), payload)
                self.assertNotIn('text', item)

    def test_legacy_auto_scan_and_text_delivery(self):
        self.file('overview.md', b'# overview')
        self.file('chart.png', b'\x89PNG\r\n\x1a\n')
        self.file('internal.zip', b'not requested')
        self.file('table.tsv', b'left\tright\n1\t2\n')
        self.assertEqual([item['name'] for item in self.collect('好了')], ['overview.md', 'chart.png'])
        items = self.collect('附件：`table.tsv`\n附件：[下载](table.tsv)')
        self.assertEqual([item['name'] for item in items], ['table.tsv'])
        self.assertEqual(items[0]['text'], 'left\tright\n1\t2\n')
        _, chart = self.collect('好了')
        self.assertEqual(chart['preview'], chart['data'])

    def test_exact_declaration_never_falls_back_to_same_named_file(self):
        self.file('draft/report.md', b'Draft')
        self.file('final/report.md', b'Final')
        errors = []
        self.assertIsNone(self.collect('附件：`missing/report.md`', delivery_errors=errors))
        self.assertIn('找不到唯一', errors[0])
        errors.clear()
        [result] = self.collect('附件：[下载](final/report.md)\n附件：`absent.md`\n附件：`missing.md`', delivery_errors=errors)
        self.assertEqual(result['text'], 'Final')
        self.assertEqual(len(errors), 2)
        self.assertIn('absent.md', errors[0])
        self.assertIn('missing.md', errors[1])
        errors.clear()
        self.assertIsNone(self.collect('交付完成', delivery_errors=errors))
        self.assertIn('同名附件', errors[0])
        self.assertIsNone(self.collect('附件：report.md'))

    def test_legacy_oversize_and_invalid_text_have_visible_failures(self):
        self.file('manual.html', b'large!')
        self.file('notes.md', b'\xff')
        errors = []
        self.assertIsNone(self.collect('交付完成', max_text_bytes=5, delivery_errors=errors))
        self.assertTrue(any('manual.html' in error and '大小上限' in error for error in errors))
        self.assertTrue(any('notes.md' in error and 'UTF-8' in error for error in errors))

    def test_legacy_exact_path_in_workspace_with_spaces_disables_scan(self):
        root = self.root / 'Application Support'
        ticket = root / 'project'
        ticket.mkdir(parents=True)
        (ticket / 'report.md').write_text('current')
        (ticket / 'draft.md').write_text('draft')
        options = dict(allowed_roots=[root], extra_dirs=[ticket])
        [item] = collect_deliverable_attachments(f"结果 {ticket / 'report.md'}。", **options)
        self.assertEqual(item['text'], 'current')
        self.assertIsNone(collect_deliverable_attachments(f"结果 `{ticket / 'final/report.md'}`", **options))

    def test_malformed_delivery_is_visible_and_never_selects_another_file(self):
        self.file('report.md', b'draft')
        for line in ('附件：report.md', '附件 ：[下载](<final/report.md>', '-\t附件：`final/report.md'):
            with self.subTest(line=line):
                errors = []
                self.assertIsNone(self.collect(line, delivery_errors=errors))
                self.assertIn('未发送', errors[0])
                self.assertEqual(strip_delivery_directives('完成\n' + line), '完成')

    def test_transport_directives_are_not_chat_links(self):
        fenced = '```text\n附件：`example.pdf`\n```'
        self.assertEqual(strip_delivery_directives(f'结果如下\n附件：`/Users/example/private.pdf`\n{fenced}'), f'结果如下\n{fenced}')

    def test_reference_boundaries_and_containment(self):
        self.file('report.pdf', b'pdf')
        self.file('report.pdf.exe', b'executable')
        self.file('.private/secret.pdf', b'secret')
        self.file('active.svg', b'<svg/>')
        outside = self.root.parent / 'outside.pdf'
        outside.write_bytes(b'private')
        (self.ticket / 'mirror.pdf').symlink_to(outside)
        rejected = ['下载 report.pdf。', '[report.pdf](https://example.com/report.pdf)',
                    '附件：[report.pdf](https://example.com/report.pdf)',
                    '附件：`report.pdf.exe`', '附件：`../outside.pdf`', '附件：`active.svg`',
                    '附件：`.private/secret.pdf`', '附件：`mirror.pdf`', f'附件：`{outside}`',
                    '```text\n附件：`report.pdf`\n```']
        for text in rejected:
            with self.subTest(text=text):
                self.assertIsNone(self.collect(text))
        [item] = self.collect('- 附件：[下载](report.pdf)')
        self.assertEqual(item['name'], 'report.pdf')
        absolute = self.file('report.pdf 终稿.pdf', b'pdf')
        [item] = self.collect(f'附件：`{absolute}`')
        self.assertEqual(item['name'], absolute.name)

    def test_legacy_documents_in_delivery_lines_warn_when_too_large(self):
        self.file('notes.txt', b'test')
        errors = []
        self.assertIsNone(self.collect('附件：[下载](notes.txt)', max_text_bytes=3, delivery_errors=errors))
        self.assertIn('文本附件超过', errors[0])
        self.assertIsNone(self.collect('[notes.txt](https://example.com/notes.txt)'))

    def test_explicit_references_are_scoped_to_one_delivery_directory(self):
        other = self.root / 'other'
        other.mkdir()
        (other / 'report.pdf').write_bytes(b'another ticket')
        self.file('report.pdf', b'this ticket')
        self.assertIsNone(self.collect(f'附件：`{other / "report.pdf"}`'))
        errors = []
        items = collect_deliverable_attachments('附件：`report.pdf`', allowed_roots=[self.root],
                                                extra_dirs=[self.ticket, other], delivery_errors=errors)
        self.assertIsNone(items)
        self.assertIn('找不到唯一', errors[0])

    def test_archive_remains_downloadable_after_original_is_removed(self):
        archive = self.ticket / 'result.zip'
        with ZipFile(archive, 'w') as stream:
            stream.writestr('result.txt', 'deliverable')
        expected = archive.read_bytes()
        db = self.root / 'conversation.sqlite'
        connection = {'assistant_id': 'delivery-test'}
        store = ProductStore(db, connection)
        try:
            identifier = store.append_assistant('delivery', '结果在这里', 1, attachments=self.collect('附件：`result.zip`'))
        finally:
            store.db.close()
        archive.unlink()
        store = ProductStore(db, connection)
        try:
            [message] = store.page()['data']
            self.assertEqual(message['id'], identifier)
            [item] = message['attachments']
            self.assertEqual(base64.b64decode(item['data'], validate=True), expected)
        finally:
            store.db.close()

    def test_binary_size_and_attachment_count_are_bounded(self):
        self.file('large.zip', b'1234')
        self.file('empty.wav', b'')
        for i in range(5):
            self.file(f'{i}.zip', b'123')
        names = ['large.zip', 'empty.wav', *(f'{i}.zip' for i in range(5))]
        errors = []
        items = self.collect('\n'.join(f'附件：`{name}`' for name in names), max_binary_bytes=3, delivery_errors=errors)
        self.assertEqual([item['name'] for item in items], ['0.zip', '1.zip', '2.zip', '3.zip'])
        self.assertEqual(len(errors), 3)
        self.assertTrue(all('未发送' in error for error in errors))

    def test_production_binary_limit_and_message_budget(self):
        limit = 4 * 1024 * 1024
        self.file('large.zip', b'a' * (limit + 1))
        self.file('first.zip', b'b' * limit)
        self.file('second.zip', b'c' * limit)
        errors = []
        items = self.collect('附件：`large.zip`\n附件：`first.zip`\n附件：`second.zip`', delivery_errors=errors)
        self.assertEqual([(item['name'], item['byte_count']) for item in items], [('first.zip', limit)])
        self.assertTrue(any('4 MiB' in error for error in errors))
        self.assertTrue(any('拆开发送' in error for error in errors))

    def test_images_above_one_mib_deliver_inline_up_to_four_mib(self):
        dream_png = b'\x89PNG\r\n\x1a\n' + (b'p' * (1_800_000 - 8))
        four_mib_png = b'\x89PNG\r\n\x1a\n' + (b'q' * (4 * 1024 * 1024 - 8))
        self.file('dream.png', dream_png)
        self.file('max-inline.png', four_mib_png)
        errors = []
        [dream_item] = self.collect('附件：`dream.png`', delivery_errors=errors)
        self.assertEqual(errors, [])
        self.assertEqual(dream_item['kind'], 'image')
        self.assertEqual(dream_item['media_type'], 'image/png')
        self.assertEqual(dream_item['byte_count'], len(dream_png))
        self.assertEqual(base64.b64decode(dream_item['data'], validate=True), dream_png)
        [four_item] = self.collect('附件：`max-inline.png`', delivery_errors=errors)
        self.assertEqual(errors, [])
        self.assertEqual(four_item['byte_count'], len(four_mib_png))
        self.assertEqual(base64.b64decode(four_item['data'], validate=True), four_mib_png)

    def test_asset_directory_offloads_large_files_and_multi_file_overflow_up_to_50_mib(self):
        assets = self.root / 'assets'
        large_png = b'\x89PNG\r\n\x1a\n' + (b'x' * (5 * 1024 * 1024))
        max_zip = b'z' * (50 * 1024 * 1024)
        too_big = b'o' * (50 * 1024 * 1024 + 1)
        large_html = ('<!doctype html><html><body>' + ('a' * 600_000) + '</body></html>').encode('utf-8')
        self.file('poster.png', large_png)
        self.file('bundle.zip', max_zip)
        self.file('huge.mp4', too_big)
        self.file('report.html', large_html)
        errors = []
        items = self.collect(
            '附件：`poster.png`\n附件：`bundle.zip`\n附件：`huge.mp4`\n附件：`report.html`',
            asset_directory=assets,
            delivery_errors=errors,
        )
        self.assertEqual([item['name'] for item in items], ['poster.png', 'bundle.zip', 'report.html'])
        self.assertEqual(len(errors), 1)
        self.assertIn('50 MiB', errors[0])
        self.assertIn('huge.mp4', errors[0])
        for item, expected in zip(items, (large_png, max_zip, large_html)):
            self.assertNotIn('data', item)
            self.assertNotIn('text', item)
            digest = item['asset_sha256']
            self.assertEqual(len(digest), 64)
            self.assertEqual((assets / digest).read_bytes(), expected)

        # Two 40 MiB files + one 30 MiB file in one message: first two succeed (80 MiB), third hits 100 MiB total limit.
        forty_a = b'A' * (40 * 1024 * 1024)
        forty_b = b'B' * (40 * 1024 * 1024)
        thirty_c = b'C' * (30 * 1024 * 1024)
        self.file('part-a.zip', forty_a)
        self.file('part-b.zip', forty_b)
        self.file('part-c.zip', thirty_c)
        total_errors = []
        total_items = self.collect(
            '附件：`part-a.zip`\n附件：`part-b.zip`\n附件：`part-c.zip`',
            asset_directory=assets,
            delivery_errors=total_errors,
        )
        self.assertEqual([item['name'] for item in total_items], ['part-a.zip', 'part-b.zip'])
        self.assertEqual(len(total_errors), 1)
        self.assertIn('100 MiB', total_errors[0])
        self.assertIn('part-c.zip', total_errors[0])

        # Two 3.5 MiB images in one message: when asset_directory is configured, BOTH offload to
        # asset_sha256 so snapshots and SSE streams never inline multi-megabyte binary blobs.
        part_a = b'\x89PNG\r\n\x1a\n' + (b'1' * (3_500_000 - 8))
        part_b = b'\x89PNG\r\n\x1a\n' + (b'2' * (3_500_000 - 8))
        self.file('a.png', part_a)
        self.file('b.png', part_b)
        pair_errors = []
        pair = self.collect('附件：`a.png`\n附件：`b.png`', asset_directory=assets, delivery_errors=pair_errors)
        self.assertEqual(pair_errors, [])
        self.assertEqual([item['name'] for item in pair], ['a.png', 'b.png'])
        self.assertNotIn('data', pair[0])
        self.assertNotIn('data', pair[1])
        self.assertEqual((assets / pair[0]['asset_sha256']).read_bytes(), part_a)
        self.assertEqual((assets / pair[1]['asset_sha256']).read_bytes(), part_b)

    @staticmethod
    def _make_test_png(padding_bytes: int = 0) -> bytes:
        import hashlib, struct, zlib
        w, h = 64, 64
        raw_rows = b''.join(b'\x00' + bytes((x * 4) % 256 for x in range(w * 3)) for _ in range(h))
        def chunk(tag, data):
            return struct.pack('>I', len(data)) + tag + data + struct.pack('>I', zlib.crc32(tag + data) & 0xFFFFFFFF)
        chunks = [
            b'\x89PNG\r\n\x1a\n',
            chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0)),
            chunk(b'IDAT', zlib.compress(raw_rows)),
        ]
        if padding_bytes > 0:
            pad = bytearray()
            hv = b'test-dream-png'
            while len(pad) < padding_bytes:
                hv = hashlib.sha256(hv).digest()
                pad.extend(hv)
            chunks.append(chunk(b'moMo', bytes(pad[:padding_bytes])))
        chunks.append(chunk(b'IEND', b''))
        return b''.join(chunks)

    def test_asset_directory_offloads_binary_and_image_deliverables_with_compact_preview(self):
        from unittest.mock import patch
        import conversation_store
        assets = self.root / 'assets'
        png_bytes = self._make_test_png(1_800_000)
        small_png_bytes = self._make_test_png(0)
        self.assertLessEqual(len(small_png_bytes), 64_000)
        pdf_bytes = b'%PDF-1.4\n' + (b'p' * 500_000)
        self.file('dream.png', png_bytes)
        self.file('tiny.png', small_png_bytes)
        self.file('deck.pdf', pdf_bytes)
        errors = []
        items = self.collect('附件：`dream.png`\n附件：`tiny.png`\n附件：`deck.pdf`', asset_directory=assets, delivery_errors=errors)
        self.assertEqual(errors, [])
        by_name = {item['name']: item for item in items}
        dream = by_name['dream.png']
        self.assertNotIn('data', dream)
        self.assertEqual(dream['byte_count'], len(png_bytes))
        self.assertEqual((assets / dream['asset_sha256']).read_bytes(), png_bytes)
        self.assertIn('preview', dream)
        self.assertLessEqual(len(base64.b64decode(dream['preview'], validate=True)), 64_000)
        tiny = by_name['tiny.png']
        self.assertNotIn('data', tiny)
        self.assertEqual(base64.b64decode(tiny['preview'], validate=True), small_png_bytes)
        deck = by_name['deck.pdf']
        self.assertNotIn('data', deck)
        self.assertEqual(deck['byte_count'], len(pdf_bytes))
        self.assertEqual((assets / deck['asset_sha256']).read_bytes(), pdf_bytes)

        # Linux CI parity: when `sips` is absent, Pillow fallback still generates a <=64 KB JPEG preview.
        with patch.object(conversation_store, '_find_media_binary', return_value=None):
            fallback_items = self.collect('附件：`dream.png`', asset_directory=assets)
        self.assertNotIn('data', fallback_items[0])
        self.assertIn('preview', fallback_items[0])
        self.assertLessEqual(len(base64.b64decode(fallback_items[0]['preview'], validate=True)), 64_000)

    def test_product_store_externalizes_historical_inline_binary_and_run_event_attachments(self):
        from unittest.mock import patch
        import conversation_store
        db = self.root / 'conversation.sqlite'
        assets = self.root / 'assets'
        png_bytes = self._make_test_png(200_000)
        png_b64 = base64.b64encode(png_bytes).decode('ascii')
        html_body = '<!doctype html><html><body>legacy-run-event-html</body></html>'
        legacy_store = ProductStore(db, {'assistant_id': 'bin-migration-test'})
        try:
            img_att = {
                'id': 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
                'name': 'legacy-dream.png',
                'kind': 'image',
                'media_type': 'image/png',
                'byte_count': len(png_bytes),
                'data': png_b64,
            }
            html_att = {
                'id': 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb',
                'name': 'legacy.html',
                'kind': 'document',
                'media_type': 'text/html',
                'byte_count': len(html_body.encode()),
                'text': html_body,
            }
            msg1_id = legacy_store.append_assistant('legacy-img', '旧图', 1, run_id='run-img', attachments=[img_att])
            msg1_row = legacy_store.db.execute('SELECT * FROM messages WHERE id=?', (msg1_id,)).fetchone()
            legacy_store.events.publish('run.event', {'run_event': {
                'event': 'message.committed', 'run_id': 'run-img', 'message': legacy_store._format_message(msg1_row),
            }})
            msg2_id = legacy_store.append_assistant('legacy-html', '旧页', 2, run_id='run-html', attachments=[html_att])
            msg2_row = legacy_store.db.execute('SELECT * FROM messages WHERE id=?', (msg2_id,)).fetchone()
            legacy_store.events.publish('run.event', {'run_event': {
                'event': 'message.committed', 'run_id': 'run-html', 'message': legacy_store._format_message(msg2_row),
            }})
            # An orphan run.event whose message is NOT in `messages` must externalize rather than drop attachments.
            legacy_store.events.publish('run.event', {'run_event': {
                'event': 'message.committed', 'run_id': 'run-orphan',
                'message': {'id': 'orphan-msg', 'seq': 99, 'role': 'assistant', 'content': '孤儿', 'attachments': [dict(img_att, id='dddddddd-dddd-dddd-dddd-dddddddddddd')]},
            }})
        finally:
            legacy_store.db.close()

        store = ProductStore(db, {'assistant_id': 'bin-migration-test'}, asset_directory=assets)
        self.addCleanup(store.db.close)
        migrated = store.externalize_inline_attachments()
        self.assertEqual(migrated, 2)
        # Watermark short-circuits repeated boots with zero table scans.
        self.assertEqual(store.externalize_inline_attachments(), 0)

        page = store.page(after=0, limit=10)
        by_content = {m['content']: m['attachments'][0] for m in page['data']}
        migrated_img = by_content['旧图']
        self.assertNotIn('data', migrated_img)
        self.assertEqual((assets / migrated_img['asset_sha256']).read_bytes(), png_bytes)
        self.assertIn('preview', migrated_img)
        self.assertLessEqual(len(base64.b64decode(migrated_img['preview'], validate=True)), 64_000)
        migrated_html = by_content['旧页']
        self.assertNotIn('text', migrated_html)
        self.assertEqual((assets / migrated_html['asset_sha256']).read_bytes(), html_body.encode('utf-8'))

        # Verify BOTH message.created AND run.event in conversation_events have zero inline data/text left,
        # while the orphan run.event kept its externalized attachment metadata.
        orphan_ev = None
        for ev in store.events.after(0):
            raw_ev = json.dumps(ev, ensure_ascii=False)
            self.assertNotIn(png_b64[:64], raw_ev)
            self.assertNotIn('legacy-run-event-html', raw_ev)
            if ev.get('kind') == 'run.event' and (ev.get('run_event', {}).get('message') or {}).get('id') == 'orphan-msg':
                orphan_ev = ev
        self.assertIsNotNone(orphan_ev)
        orphan_att = orphan_ev['run_event']['message']['attachments'][0]
        self.assertNotIn('data', orphan_att)
        self.assertEqual(orphan_att['asset_sha256'], migrated_img['asset_sha256'])

        # Edge cases: invalid {data, text} combo, corrupt base64, and unavailable thumbnailer must never crash or corrupt.
        bad_combo = {'id': 'e1', 'kind': 'document', 'media_type': 'application/pdf', 'data': png_b64, 'text': 'keep-both-guard'}
        corrupt_b64 = {'id': 'e2', 'kind': 'image', 'media_type': 'image/png', 'data': '!!!not-base64!!!'}
        rewritten_bad, changed_bad = conversation_store.externalize_attachments([bad_combo, corrupt_b64], assets)
        self.assertFalse(changed_bad)
        self.assertEqual(rewritten_bad, [bad_combo, corrupt_b64])
        with patch.object(conversation_store, '_generate_image_preview_jpeg', return_value=None):
            no_thumb, changed_no_thumb = conversation_store.externalize_attachments([dict(img_att)], assets)
        self.assertTrue(changed_no_thumb)
        self.assertNotIn('data', no_thumb[0])
        self.assertNotIn('preview', no_thumb[0])
        self.assertEqual(no_thumb[0]['asset_sha256'], migrated_img['asset_sha256'])

        # New assistant writes with inline data also externalize automatically when asset_directory is set,
        # and rows inserted directly after the watermark are picked up on the next migration pass.
        store.append_assistant('new-inline-img', '新图', 3, run_id='run-new', attachments=[dict(img_att, id='cccccccc-cccc-cccc-cccc-cccccccccccc')])
        new_msg = [m for m in store.page(after=0, limit=10)['data'] if m['content'] == '新图'][0]
        self.assertNotIn('data', new_msg['attachments'][0])
        self.assertEqual((assets / new_msg['attachments'][0]['asset_sha256']).read_bytes(), png_bytes)
        with store.db:
            store.db.execute(
                "INSERT INTO messages(id,role,content,created_at,attachments_json) VALUES(?,?,?,?,?)",
                ('post-wm-msg', 'assistant', '补录', 4, json.dumps([dict(img_att, id='eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee')])),
            )
        self.assertEqual(store.externalize_inline_attachments(), 1)
        self.assertEqual(store.externalize_inline_attachments(), 0)

    def test_all_text_and_story_deliverables_offload_to_asset_when_store_available(self):
        assets = self.root / 'assets'
        normal_html = ('<!doctype html><html><body>' + ('<div>bubble</div>' * 3000) + '</body></html>').encode('utf-8')
        story_html = (
            '<!doctype html><html><head><meta name="momo-presentation" content="story"></head>'
            '<body>' + ('<section>slide</section>' * 2500) + '</body></html>'
        ).encode('utf-8')
        small_md = b'# Short note\nOffloaded too.\n'
        self.assertGreater(len(normal_html), 32 * 1024)
        self.assertGreater(len(story_html), 32 * 1024)
        self.file('preview.html', normal_html)
        self.file('story.html', story_html)
        self.file('note.md', small_md)
        errors = []
        items = self.collect(
            '附件：`preview.html`\n附件：`story.html`\n附件：`note.md`',
            asset_directory=assets,
            delivery_errors=errors,
        )
        self.assertEqual(errors, [])
        by_name = {item['name']: item for item in items}
        for name, expected in (('preview.html', normal_html), ('story.html', story_html), ('note.md', small_md)):
            item = by_name[name]
            self.assertNotIn('text', item)
            self.assertEqual(item['byte_count'], len(expected))
            self.assertEqual((assets / item['asset_sha256']).read_bytes(), expected)
        self.assertNotIn('presentation', by_name['preview.html'])
        self.assertEqual(by_name['story.html'].get('presentation'), 'story')
        self.assertNotIn('presentation', by_name['note.md'])

    def test_product_store_externalizes_existing_and_new_text_attachments(self):
        db = self.root / 'conversation.sqlite'
        assets = self.root / 'assets'
        legacy_store = ProductStore(db, {'assistant_id': 'migration-test'})
        try:
            html_body = '<!doctype html><html><body>hello</body></html>'
            story_body = '<!doctype html><html><head><meta name="momo-presentation" content="story" /></head><body>周记</body></html>'
            md_body = '# 纪要\n短文本\n'
            pdf_extracted = 'Extracted PDF text must stay inline.'
            legacy_store.append_assistant(
                'legacy-html', '旧 HTML', 1,
                attachments=[
                    {'id': '11111111-1111-1111-1111-111111111111', 'name': 'preview.html', 'kind': 'document',
                     'media_type': 'text/html', 'byte_count': len(html_body.encode()), 'text': html_body},
                    {'id': '22222222-2222-2222-2222-222222222222', 'name': 'MoMo-周记-2026-12-14.html', 'kind': 'document',
                     'media_type': 'text/html', 'byte_count': len(story_body.encode()), 'text': story_body},
                    {'id': '33333333-3333-3333-3333-333333333333', 'name': 'note.md', 'kind': 'document',
                     'media_type': 'text/markdown', 'byte_count': len(md_body.encode()), 'text': md_body},
                ],
            )
            legacy_store.accept(
                '44444444-4444-4444-4444-444444444444', '看看 PDF', 'scope',
                attachments=[
                    {'id': '55555555-5555-5555-5555-555555555555', 'name': 'contract.pdf', 'kind': 'document',
                     'media_type': 'application/pdf', 'byte_count': len(pdf_extracted.encode()), 'text': pdf_extracted},
                ],
            )
        finally:
            legacy_store.db.close()

        store = ProductStore(db, {'assistant_id': 'migration-test'}, asset_directory=assets)
        self.addCleanup(store.db.close)
        migrated = store.externalize_inline_text_attachments()
        self.assertEqual(migrated, 1)
        self.assertEqual(store.externalize_inline_text_attachments(), 0)

        # New writes with asset_directory also externalize messages while keeping user inputs intact.
        new_md = '# New user markdown\n'
        store.accept(
            '66666666-6666-6666-6666-666666666666', '新 MD', 'scope',
            attachments=[
                {'id': '77777777-7777-7777-7777-777777777777', 'name': 'user.md', 'kind': 'document',
                 'media_type': 'text/markdown', 'byte_count': len(new_md.encode()), 'text': new_md},
            ],
        )
        input_row = store.db.execute(
            "SELECT attachments_json FROM inputs WHERE operation_id=?",
            ('66666666-6666-6666-6666-666666666666',),
        ).fetchone()
        self.assertEqual(json.loads(input_row['attachments_json'])[0]['text'], new_md)

        page = store.page(after=0, limit=10)
        by_content = {m['content']: m['attachments'] for m in page['data']}
        legacy_atts = {a['name']: a for a in by_content['旧 HTML']}
        for name, raw in (
            ('preview.html', html_body.encode('utf-8')),
            ('MoMo-周记-2026-12-14.html', story_body.encode('utf-8')),
            ('note.md', md_body.encode('utf-8')),
        ):
            self.assertNotIn('text', legacy_atts[name])
            self.assertEqual((assets / legacy_atts[name]['asset_sha256']).read_bytes(), raw)
        self.assertEqual(legacy_atts['MoMo-周记-2026-12-14.html'].get('presentation'), 'story')
        self.assertNotIn('presentation', legacy_atts['preview.html'])
        # Extracted PDF text keeps inline payload because client decodes application/pdf as binary.
        self.assertEqual(by_content['看看 PDF'][0]['text'], pdf_extracted)
        self.assertNotIn('asset_sha256', by_content['看看 PDF'][0])
        # New user markdown message is offloaded in messages table.
        user_md_att = by_content['新 MD'][0]
        self.assertNotIn('text', user_md_att)
        self.assertEqual((assets / user_md_att['asset_sha256']).read_bytes(), new_md.encode('utf-8'))

    def test_history_pages_respect_wire_budget_in_both_directions(self):
        payload = b'a' * (4 * 1024 * 1024)
        self.file('report.zip', payload)
        items = self.collect('附件：`report.zip`')
        store = ProductStore(self.root / 'conversation.sqlite', {'assistant_id': 'delivery-test'})
        self.addCleanup(store.db.close)
        for n in range(3):
            store.append_assistant(str(n), '已完成', n, attachments=items)
        for backwards in (False, True):
            seqs = []
            cursor = 4 if backwards else 0
            for index in range(3):
                page = store.page(**({'before': cursor} if backwards else {'after': cursor}))
                [message] = page['data']
                seqs.append(message['seq'])
                self.assertLess(len(json.dumps(page)), 6 * 1024 * 1024)
                self.assertEqual(base64.b64decode(message['attachments'][0]['data']), payload)
                self.assertEqual(page['has_more'], index < 2)
                cursor = page['next_cursor']
            self.assertEqual(seqs, [3, 2, 1] if backwards else [1, 2, 3])

    def test_video_deliverable_extracts_bounded_poster_and_duration(self):
        import shutil
        import subprocess
        ffmpeg = shutil.which('ffmpeg') or ('/opt/homebrew/bin/ffmpeg' if Path('/opt/homebrew/bin/ffmpeg').exists() else None)
        if not ffmpeg:
            self.skipTest('ffmpeg unavailable')
        video_path = self.ticket / 'starry-night-cat.mp4'
        proc = subprocess.run(
            [
                ffmpeg, '-y', '-v', 'error',
                '-f', 'lavfi', '-i', 'color=c=#1b2a5b:s=320x200:d=2.0',
                '-c:v', 'libx264', '-pix_fmt', 'yuv420p',
                str(video_path),
            ],
            check=False,
        )
        if proc.returncode != 0 or not video_path.is_file():
            self.skipTest('ffmpeg could not synthesize mp4')
        [item] = self.collect('附件：`starry-night-cat.mp4`')
        self.assertEqual(item['kind'], 'document')
        self.assertEqual(item['media_type'], 'video/mp4')
        self.assertIn('preview', item)
        poster_bytes = base64.b64decode(item['preview'], validate=True)
        self.assertGreater(len(poster_bytes), 200)
        self.assertLessEqual(len(poster_bytes), 64_000)
        self.assertIn('duration_seconds', item)
        self.assertGreaterEqual(item['duration_seconds'], 1.5)
        self.assertLessEqual(item['duration_seconds'], 2.5)


if __name__ == '__main__':
    unittest.main()

import base64
from pathlib import Path
import sys
import tempfile
import unittest
from zipfile import ZipFile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'Apps/MacApp/Runtime'))
from conversation_store import ProductStore, collect_deliverable_attachments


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
                [item] = self.collect(f'[下载](<{name}>)')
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
        items = self.collect('`table.tsv` 和 `table.tsv`')
        self.assertEqual([item['name'] for item in items], ['table.tsv', 'overview.md', 'chart.png'])
        self.assertEqual(items[0]['text'], 'left\tright\n1\t2\n')
        self.assertEqual(items[2]['preview'], items[2]['data'])

    def test_reference_boundaries_and_containment(self):
        self.file('report.pdf', b'pdf')
        self.file('report.pdf.exe', b'executable')
        self.file('.private/secret.pdf', b'secret')
        self.file('active.svg', b'<svg/>')
        outside = self.root.parent / 'outside.pdf'
        outside.write_bytes(b'private')
        (self.ticket / 'mirror.pdf').symlink_to(outside)
        rejected = ['https://example.com/report.pdf', 'https://example.com/?file=report.pdf',
                    '`report.pdf.exe`', 'report.pdf.exe', '`../outside.pdf`', '`active.svg`',
                    '`.private/secret.pdf`', '`mirror.pdf`', str(outside)]
        for text in rejected:
            with self.subTest(text=text):
                self.assertIsNone(self.collect(text))
        [item] = self.collect('下载 report.pdf。')
        self.assertEqual(item['name'], 'report.pdf')
        absolute = self.file('含空格 报告.pdf', b'pdf')
        [item] = self.collect(f'文件：`{absolute}`')
        self.assertEqual(item['name'], absolute.name)
        self.assertIsNone(self.collect(f'https://example.com{self.ticket}/report.pdf'))

    def test_archive_remains_downloadable_after_original_is_removed(self):
        archive = self.ticket / 'result.zip'
        with ZipFile(archive, 'w') as stream:
            stream.writestr('result.txt', 'deliverable')
        expected = archive.read_bytes()
        db = self.root / 'conversation.sqlite'
        connection = {'assistant_id': 'delivery-test'}
        store = ProductStore(db, connection)
        try:
            identifier = store.append_assistant('delivery', '结果在这里', 1, attachments=self.collect('`result.zip`'))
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
        items = self.collect('large.zip empty.wav 0.zip 1.zip 2.zip 3.zip 4.zip', max_image_bytes=3)
        self.assertEqual([item['name'] for item in items], ['0.zip', '1.zip', '2.zip', '3.zip'])


if __name__ == '__main__':
    unittest.main()

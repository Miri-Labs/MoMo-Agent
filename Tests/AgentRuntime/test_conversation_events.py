"""Durable replay over a single paired HTTP stream, including idle revocation."""
import asyncio
import gzip
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
import uuid
from aiohttp import ClientSession, web
from aiohttp.test_utils import TestServer

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT/'Apps/MacApp/Runtime'), str(ROOT/'Apps/MacApp/Access')]
from conversation_store import ProductStore
from access_server import AccessService
from rtc_transport import permitted_route


class ConversationEventsTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.path = Path(self.temp.name)/'conversation.sqlite'
        self.connection = {'assistant_id':'fixture'}
        self.store = ProductStore(self.path, self.connection)
        self.accepted = 0; self.authorized = True
        async def subscribe(request):
            self.accepted += 1
            return await self.store.events.subscribe(request, lambda: True, heartbeat=0.02)
        async def submit(request):
            value = await request.json()
            row = self.store.accept(value['operation_id'], value['content'], 'fixture')
            return web.json_response({'run_id':row['run_id'], 'status':'queued'})
        app = web.Application(); app.router.add_get('/momo/v1/conversation/subscribe', subscribe)
        app.router.add_post('/momo/v1/conversation/messages', submit)
        async def snapshot(request):
            return web.json_response({'history': 'conversation' * 10_000})
        app.router.add_get('/momo/v1/conversation/snapshot', snapshot)
        async def audio_chunks(request):
            items = [{'chunk_id': f'chunk-{i}', 'path': '/Users/example/MoMoAgent/audio/' + ('x' * 64), 'exists': True} for i in range(400)]
            return web.json_response({'source_id': request.query.get('source_id', ''), 'chunks': items})
        async def audio_chunks_post(_req):
            return web.json_response({'accepted': True})
        app.router.add_get('/v1/audio/chunks', audio_chunks)
        app.router.add_post('/v1/audio/chunks', audio_chunks_post)
        async def work_detail(request):
            work_id = request.match_info['work_id']
            activities = [
                {'id': f'act-{i}', 'kind': 'tool', 'title': f'读取文件 {i}', 'status': 'completed',
                 'output': ('detail output line ' * 120)}
                for i in range(40)
            ]
            return web.json_response({
                'id': work_id, 'ticket_id': work_id.split(':', 1)[-1], 'title': '排查任务详情加载',
                'status': 'completed', 'status_label': '已完成', 'cancellable': False,
                'thread_messages': [
                    {'id': 'u1', 'role': 'user', 'text': '查一下为什么不加载', 'turn': 1, 'timestamp': 100},
                    {'id': 'a1', 'role': 'assistant', 'text': '已定位根因并修复。', 'turn': 1, 'timestamp': 105},
                ],
                'activities': activities,
            })
        async def work_message(_req):
            return web.json_response({'id': 'op-1', 'ticket_id': 'agy-chat-1', 'mode': 'attached', 'accepted': True, 'duplicate': False})
        app.router.add_get('/momo/v1/conversation/work/{work_id}', work_detail)
        app.router.add_post('/momo/v1/conversation/work/{work_id}/message', work_message)
        self.native = TestServer(app); await self.native.start_server()
        self.session = ClientSession()
        service = AccessService.__new__(AccessService); service.tunnel = SimpleNamespace(enabled=True)
        service.store = SimpleNamespace(authorized=lambda token:self.authorized and token=='paired', device_id=lambda _: 'device')
        async def forward(method,path,body=None,context=False,headers=None,streaming=False):
            return await self.session.request(method,self.native.make_url(path),data=body,headers=headers)
        service.upstream = forward
        app = web.Application(); app.router.add_route('*','/{tail:.*}',service.public)
        self.public = TestServer(app); await self.public.start_server()
        self.headers = {'Authorization':'Bearer paired'}

    async def asyncTearDown(self):
        await self.session.close(); await self.public.close(); await self.native.close()
        self.store.db.close(); self.temp.cleanup()

    async def frame(self, response, kind=None):
        async with asyncio.timeout(2):
            while True:
                line = await response.content.readline()
                if not line: return None
                if line.startswith(b'data:'):
                    value=json.loads(line[5:])
                    if kind is None or value['kind']==kind:return value

    async def test_snapshot_compression_preserves_history_for_both_clients(self):
        url = self.public.make_url('/momo/v1/conversation/snapshot')
        async with ClientSession(auto_decompress=False) as client:
            async with client.get(url, headers={**self.headers, 'Accept-Encoding': 'identity'}) as plain:
                self.assertEqual(plain.status, 200)
                self.assertNotIn('Content-Encoding', plain.headers)
                original = await plain.read()
            async with client.get(url, headers={**self.headers, 'Accept-Encoding': 'gzip'}) as compressed:
                self.assertEqual(compressed.headers['Content-Encoding'], 'gzip')
                body = await compressed.read()
                self.assertLess(len(body), len(original))
                self.assertEqual(gzip.decompress(body), original)

    async def test_audio_chunks_list_get_uses_gzip_while_post_stays_plain(self):
        url = self.public.make_url('/context/v1/audio/chunks?source_id=lib/sess')
        async with ClientSession(auto_decompress=False) as client:
            async with client.get(url, headers={**self.headers, 'Accept-Encoding': 'identity'}) as plain:
                self.assertEqual(plain.status, 200)
                self.assertNotIn('Content-Encoding', plain.headers)
                original = await plain.read()
            async with client.get(url, headers={**self.headers, 'Accept-Encoding': 'gzip'}) as compressed:
                self.assertEqual(compressed.status, 200)
                self.assertEqual(compressed.headers['Content-Encoding'], 'gzip')
                body = await compressed.read()
                self.assertLess(len(body) * 4, len(original))
                self.assertEqual(gzip.decompress(body), original)
            async with client.post(url, headers={**self.headers, 'Accept-Encoding': 'gzip'}, data=b'{}') as post_resp:
                self.assertEqual(post_resp.status, 200)
                self.assertNotIn('Content-Encoding', post_resp.headers)

    async def test_work_detail_get_uses_gzip_while_post_action_stays_plain(self):
        detail_url = self.public.make_url('/momo/v1/conversation/work/superagent%3Aagy-chat-2050e75cb5')
        post_url = self.public.make_url('/momo/v1/conversation/work/superagent%3Aagy-chat-2050e75cb5/message')
        async with ClientSession(auto_decompress=False) as client:
            async with client.get(detail_url, headers={**self.headers, 'Accept-Encoding': 'identity'}) as plain:
                self.assertEqual(plain.status, 200)
                self.assertEqual(plain.headers.get('Vary'), 'Accept-Encoding')
                self.assertNotIn('Content-Encoding', plain.headers)
                original = await plain.read()
                self.assertGreater(len(original), 80_000)
            async with client.get(detail_url, headers={**self.headers, 'Accept-Encoding': 'gzip'}) as compressed:
                self.assertEqual(compressed.status, 200)
                self.assertEqual(compressed.headers.get('Vary'), 'Accept-Encoding')
                self.assertEqual(compressed.headers.get('Content-Encoding'), 'gzip')
                body = await compressed.read()
                self.assertLess(len(body) * 4, len(original))
                self.assertEqual(gzip.decompress(body), original)
            async with client.get(detail_url, headers={**self.headers, 'Accept-Encoding': 'br, gzip;q=0.5'}) as weighted:
                self.assertEqual(weighted.status, 200)
                self.assertEqual(weighted.headers.get('Content-Encoding'), 'gzip')
                self.assertEqual(gzip.decompress(await weighted.read()), original)
            async with client.get(detail_url, headers={**self.headers, 'Accept-Encoding': 'gzip;q=0'}) as opted_out:
                self.assertEqual(opted_out.status, 200)
                self.assertNotIn('Content-Encoding', opted_out.headers)
                self.assertEqual(await opted_out.read(), original)
            async with client.get(detail_url, headers={**self.headers, 'Accept-Encoding': ''}) as missing_enc:
                self.assertEqual(missing_enc.status, 200)
                self.assertNotIn('Content-Encoding', missing_enc.headers)
                self.assertEqual(await missing_enc.read(), original)
            async with client.post(post_url, headers={**self.headers, 'Accept-Encoding': 'gzip'}, json={'operation_id': 'op-1', 'content': '继续'}) as post_resp:
                self.assertEqual(post_resp.status, 200)
                self.assertNotIn('Content-Encoding', post_resp.headers)

    async def test_two_independent_posts_and_background_reply_share_one_subscription(self):
        async with self.session.get(self.public.make_url('/momo/v1/conversation/subscribe?after=0'),headers=self.headers) as stream:
            ready = await self.frame(stream)
            self.assertEqual('ready', ready['kind'])
            self.assertEqual(ready['head_cursor'], self.store.events.cursor)
            for content in ['first','second']:
                operation=str(uuid.uuid4())
                async with self.session.post(self.public.make_url('/momo/v1/conversation/messages'),
                        headers=self.headers,json={'operation_id':operation,'content':content}) as response:
                    run=(await response.json())['run_id']
                event=await self.frame(stream,'message.created')
                self.assertEqual(content,event['message']['content'])
                self.store.append_assistant('answer:'+operation,'done '+content,1,run)
                self.assertEqual('done '+content,(await self.frame(stream,'message.created'))['message']['content'])
            self.assertEqual(1,self.accepted)

    async def test_byte_limited_replay_resumes_without_skipping_whole_events(self):
        for n in range(3):
            self.store.append_assistant(f'replay:{n}', '归' * 1000, n)
        cursor = 0
        for expected in range(1, 4):
            [event] = self.store.events.after(cursor, max_payload_bytes=5000)
            cursor = event['cursor']
            self.assertEqual(cursor, expected)
            self.assertEqual(event['message']['content'], '归' * 1000)
        self.assertEqual(self.store.events.after(cursor, max_payload_bytes=5000), [])

    async def test_commit_between_snapshot_and_subscribe_replays_after_restart(self):
        before=self.store.events.cursor
        operation=str(uuid.uuid4());self.store.accept(operation,'offline','scope')
        after=self.store.events.cursor
        self.store.accept(operation,'offline','scope')
        self.assertEqual(after,self.store.events.cursor,'Duplicate operation cannot emit another event')
        self.store.db.close(); self.store=ProductStore(self.path,self.connection)
        async with self.session.get(self.public.make_url(f'/momo/v1/conversation/subscribe?after={before}'),headers=self.headers) as stream:
            event=await self.frame(stream,'message.created')
            self.assertEqual(after,event['cursor']);self.assertEqual('offline',event['message']['content'])
        async with self.session.get(self.public.make_url(f'/momo/v1/conversation/subscribe?after={after}'),headers=self.headers) as stream:
            await self.frame(stream,'ready')
            self.assertEqual('heartbeat',(await self.frame(stream))['kind'])

    async def test_phone_disconnect_does_not_lose_completion_and_reopen_replays_once(self):
        operation = str(uuid.uuid4())
        async with self.session.post(self.public.make_url('/momo/v1/conversation/messages'),
                headers=self.headers, json={'operation_id': operation, 'content': 'finish later'}) as response:
            run = (await response.json())['run_id']
        async with self.session.get(self.public.make_url('/momo/v1/conversation/subscribe?after=0'), headers=self.headers) as stream:
            receipt = await self.frame(stream, 'message.created')
        # No connected phone or subscriber when the independent native result is committed.
        identifier = self.store.append_assistant('completed:'+operation, 'durable answer', 1, run)
        self.store.append_assistant('completed:'+operation, 'durable answer', 1, run)
        async with asyncio.timeout(2):
            while self.store.events.listeners: await asyncio.sleep(0.01)
        self.store.db.close(); self.store = ProductStore(self.path, self.connection)
        async with self.session.get(self.public.make_url(f'/momo/v1/conversation/subscribe?after={receipt["cursor"]}'), headers=self.headers) as stream:
            result = await self.frame(stream, 'message.created')
            self.assertEqual(identifier, result['message']['id'])
            self.assertEqual('durable answer', result['message']['content'])
            self.assertEqual('heartbeat', (await self.frame(stream))['kind'])
        self.assertEqual(2, len(self.store.page()['data']))

    async def test_rollback_has_no_event_and_idle_revocation_closes_stream(self):
        with self.assertRaises(RuntimeError):
            with self.store.db:
                self.store.events.append('message.created',{'message':{'content':'uncommitted'}})
                raise RuntimeError()
        self.assertEqual(0,self.store.events.cursor)
        async with self.session.get(self.public.make_url('/momo/v1/conversation/subscribe?after=0'),headers=self.headers) as stream:
            await self.frame(stream,'ready'); self.authorized=False
            async with asyncio.timeout(2):self.assertEqual(b'',(await stream.read()).strip())
        async with self.session.get(self.public.make_url('/momo/v1/conversation/subscribe?after=0'),headers=self.headers) as response:
            self.assertEqual(401,response.status)

    async def test_cursor_validation_and_changed_state_deduplication(self):
        self.store.events.changed('run:r','run.updated',{'run':{'run_id':'r','status':'running'}})
        cursor=self.store.events.cursor
        self.store.events.changed('run:r','run.updated',{'run':{'status':'running','run_id':'r'}})
        self.assertEqual(cursor,self.store.events.cursor)
        async with self.session.get(self.public.make_url('/momo/v1/conversation/subscribe?after=999'),headers=self.headers) as response:
            self.assertEqual(409,response.status)
        for suffix in ['?after=-1','?after=0&after=1','?after=0&url=http://example.com','?after=0&domains=2']:
            self.assertIsNone(permitted_route('GET','/momo/v1/conversation/subscribe'+suffix))
        self.assertIsNotNone(permitted_route('GET','/momo/v1/conversation/subscribe?after=0&domains=1'))

    async def test_ephemeral_domain_invalidation_requires_opt_in_and_preserves_cursor(self):
        cursor_before = self.store.events.cursor
        async with self.session.get(self.public.make_url('/momo/v1/conversation/subscribe?after=0'), headers=self.headers) as legacy_stream, \
                   self.session.get(self.public.make_url('/momo/v1/conversation/subscribe?after=0&domains=1'), headers=self.headers) as opt_in_stream:
            self.assertEqual('ready', (await self.frame(legacy_stream))['kind'])
            self.assertEqual('ready', (await self.frame(opt_in_stream))['kind'])
            self.store.events.publish_ephemeral('resource.changed', {'resource': 'illustrations'})
            pushed = await self.frame(opt_in_stream, 'resource.changed')
            self.assertEqual('illustrations', pushed['resource'])
            self.assertNotIn('cursor', pushed)
            self.store.events.publish_ephemeral('resource.changed', {'resource': 'today'})
            pushed_today = await self.frame(opt_in_stream, 'resource.changed')
            self.assertEqual('today', pushed_today['resource'])
            self.assertNotIn('cursor', pushed_today)
            # Legacy subscriber without domains=1 receives heartbeat, never resource.changed.
            legacy_next = await self.frame(legacy_stream)
            self.assertEqual('heartbeat', legacy_next['kind'])
            self.assertEqual(cursor_before, self.store.events.cursor)

    async def test_close_wakes_and_ends_active_sse_subscribers_cleanly(self):
        async with self.session.get(self.public.make_url('/momo/v1/conversation/subscribe?after=0'), headers=self.headers) as stream:
            await self.frame(stream, 'ready')
            self.assertTrue(self.store.events.listeners)
            self.store.events.close()
            async with asyncio.timeout(1):
                self.assertEqual(b'', (await stream.read()).strip())
            self.assertFalse(self.store.events.listeners)

    async def test_chunked_sse_write_survives_slow_consumer_within_per_chunk_timeout(self):
        """A multi-chunk SSE frame whose total transfer exceeds write_timeout must succeed as long as each 64 KiB chunk makes progress, while a stalled chunk still aborts and cleans up listeners."""
        from unittest.mock import patch
        body_text = 'x' * (192 * 1024)
        self.store.append_assistant('slow-sse-msg', body_text, 1)
        written = bytearray()
        frame_done = asyncio.Event()

        class SlowStreamResponse(web.StreamResponse):
            async def write(self, data):
                # Each 64 KiB chunk completes in 0.08s (< 0.25s write_timeout),
                # whereas a monolithic 192 KiB write would take ~0.32s (> 0.25s) and fail.
                delay = 0.08 * max(1, (len(data) + 65535) // 65536)
                await asyncio.sleep(delay)
                written.extend(data)
                if b'"message.created"' in written and written.endswith(b'\n\n'):
                    frame_done.set()

        class DummyRequest:
            query = type('Q', (), {'__iter__': lambda s: iter(['after']), 'getall': lambda s, k: ['0'], '__getitem__': lambda s, k: '0'})()

        async def _noop_prepare(self_resp, req):
            return None

        with patch.object(web, 'StreamResponse', SlowStreamResponse), \
             patch.object(SlowStreamResponse, 'prepare', _noop_prepare):
            task = asyncio.create_task(
                self.store.events.subscribe(DummyRequest(), lambda: True, heartbeat=10, write_timeout=0.25)
            )
            await asyncio.wait_for(frame_done.wait(), timeout=2.0)
            self.store.events.close()
            await asyncio.wait_for(task, timeout=2.0)

        self.assertFalse(self.store.events.listeners)
        decoded = written.decode('utf-8')
        frames = [json.loads(line[6:]) for line in decoded.splitlines() if line.startswith('data: ')]
        msg_frame = next(f for f in frames if f.get('kind') == 'message.created')
        self.assertEqual(msg_frame['message']['content'], body_text)

        # Negative control: a genuinely stalled chunk (> write_timeout) must abort and remove its listener.
        self.store.events._closing = False
        forced_close = False

        class StalledStreamResponse(web.StreamResponse):
            async def write(self, data):
                await asyncio.sleep(1.0)
            def force_close(self):
                nonlocal forced_close
                forced_close = True

        with patch.object(web, 'StreamResponse', StalledStreamResponse), \
             patch.object(StalledStreamResponse, 'prepare', _noop_prepare):
            await asyncio.wait_for(
                self.store.events.subscribe(DummyRequest(), lambda: True, heartbeat=10, write_timeout=0.10),
                timeout=1.0,
            )
        self.assertTrue(forced_close)
        self.assertFalse(self.store.events.listeners)

    def test_append_assistant_emits_and_persists_optional_notification_kind(self):
        self.store.append_assistant('superagent:ack-1', '好嘞，我去查一下～', 100.0, run_id='run_1', notification_kind='acknowledgement')
        self.store.append_assistant('superagent:res-1', '已经查清啦。', 101.0, run_id='run_1', notification_kind='result')
        self.store.append_assistant('superagent:legacy-1', '普通消息', 102.0, run_id='run_1')
        rows = self.store.db.execute("SELECT payload FROM conversation_events WHERE kind='message.created' ORDER BY cursor").fetchall()
        msgs = [json.loads(r['payload'])['message'] for r in rows[-3:]]
        self.assertEqual(msgs[0].get('notification_kind'), 'acknowledgement')
        self.assertEqual(msgs[1].get('notification_kind'), 'result')
        self.assertNotIn('notification_kind', msgs[2])
        # Snapshot / history recovery via store.page() must preserve notification_kind so acknowledgements/progress never bypass suppression.
        page_msgs = self.store.page(after=0, limit=10)['data'][-3:]
        self.assertEqual(page_msgs[0].get('notification_kind'), 'acknowledgement')
        self.assertEqual(page_msgs[1].get('notification_kind'), 'result')
        self.assertNotIn('notification_kind', page_msgs[2])

    def test_promote_message_notification_kind_reconciles_events_and_respects_cas(self):
        mid = self.store.append_assistant('superagent:agy-router-r1-seg-0', '最后一段', 200.0, run_id='run_seg', notification_kind='progress')
        # Mismatched expected_from must leave both messages and conversation_events untouched.
        unchanged = self.store.promote_message_notification_kind(mid, 'result', expected_from='acknowledgement')
        self.assertEqual(unchanged['notification_kind'], 'progress')
        replayed_before = [ev['message'] for ev in self.store.events.after(0) if ev['kind'] == 'message.created' and ev['message']['id'] == mid]
        self.assertEqual(replayed_before[-1]['notification_kind'], 'progress')

        # Matching expected_from must atomically promote BOTH messages and conversation_events for SSE replay parity.
        promoted = self.store.promote_message_notification_kind(mid, 'result', expected_from='progress')
        self.assertEqual(promoted['notification_kind'], 'result')
        replayed_after = [ev['message'] for ev in self.store.events.after(0) if ev['kind'] == 'message.created' and ev['message']['id'] == mid]
        self.assertEqual(replayed_after[-1]['notification_kind'], 'result')
        page_msg = next(m for m in self.store.page(after=0, limit=10)['data'] if m['id'] == mid)
        self.assertEqual(page_msg['notification_kind'], 'result')

        # Idempotent append_assistant retry backfills missing notification_kind and reconciles conversation_events.
        legacy_id = self.store.append_assistant('superagent:legacy-backfill', '旧消息', 201.0, run_id='run_old')
        self.store.append_assistant('superagent:legacy-backfill', '旧消息', 201.0, run_id='run_old', notification_kind='proactive')
        replayed_backfill = [ev['message'] for ev in self.store.events.after(0) if ev['kind'] == 'message.created' and ev['message']['id'] == legacy_id]
        self.assertEqual(replayed_backfill[-1]['notification_kind'], 'proactive')


if __name__=='__main__':unittest.main()

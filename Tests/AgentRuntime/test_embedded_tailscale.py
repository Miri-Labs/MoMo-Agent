import asyncio
import json
import re
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, MagicMock, Mock, patch
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'Apps/MacApp/Access'))
from tunnel import TunnelLifecycle, EmbeddedTailscale
from access_server import AccessService, errors, public_application
from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer


def _strip_timing_suffix(entry: str) -> str:
    return re.sub(r' ms=\d+(?: bytes=\d+)?$', '', entry)


class EmbeddedTests(unittest.IsolatedAsyncioTestCase):
    async def test_self_revoke_only_revokes_the_bearer_device(self):
        with tempfile.TemporaryDirectory() as directory:
            service = object.__new__(AccessService)
            service.data = Path(directory)
            (service.data / 'access').mkdir()
            service.tunnel = Mock(enabled=True)
            service.store = Mock()
            service.store.authorized.side_effect = lambda token: token == 'valid'
            service.store.device_id.return_value = 'caller'
            async with TestClient(TestServer(public_application(service))) as client:
                response = await client.post('/pair/revoke')
                self.assertEqual(401, response.status)
                service.store.revoke.assert_not_called()
                response = await client.post('/pair/revoke', headers={'Authorization': 'Bearer valid'},
                                             json={'id': 'another-device'})
                self.assertEqual({'revoked': True}, await response.json())
                service.store.device_id.assert_called_once_with('valid')
                service.store.revoke.assert_called_once_with('caller')

    async def test_phone_attempt_is_recorded_on_arrival_and_at_headers(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'access').mkdir()
            async def unauthorized(request):
                raise web.HTTPUnauthorized()
            service = type('Service', (), {'data': root, 'public': staticmethod(unauthorized)})()
            trace = '72273700-f778-4ab7-b309-05b42fe1417e'
            headers = {'X-MoMo-Connection-Attempt': trace, 'Authorization': 'Bearer private-token'}
            async with TestClient(TestServer(public_application(service))) as client:
                response = await client.get('/v1/capabilities?private-query', headers=headers)
                self.assertEqual(401, response.status)
                await client.get('/momo/v1/conversation/works?limit=15', headers=headers)
                await client.get('/private-path', headers=headers)
                await client.get('/v1/capabilities', headers={'X-MoMo-Connection-Attempt': 'private-id'})
            lines = (root / 'access/phone-link.log').read_text().splitlines()
            entries = [line.split(' ', 1)[1] for line in lines]
            self.assertEqual([_strip_timing_suffix(e) for e in entries],
                             [f'{trace} received /v1/capabilities', f'{trace} response 401',
                              f'{trace} received /momo/v1/conversation/works', f'{trace} response 401'])
            for resp_line in (entries[1], entries[3]):
                self.assertRegex(resp_line, r'response 401 ms=\d+ bytes=\d+$')

    async def test_audio_failure_log_identifies_the_stage_without_request_data(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'access').mkdir()
            service = object.__new__(AccessService)
            service.data = root
            service.tunnel = Mock(enabled=True)
            service.store = Mock()
            service.store.authorized.return_value = True
            service.store.device_id.return_value = 'fixture-device'
            service.upstream = AsyncMock(side_effect=asyncio.TimeoutError('private detail'))
            trace = '72273700-f778-4ab7-b309-05b42fe1417e'
            headers = {'X-MoMo-Connection-Attempt': trace, 'Authorization': 'Bearer private-token'}
            path = '/context/v1/audio/chunks/batch'
            async with TestClient(TestServer(public_application(service))) as client:
                with patch.object(web.Request, 'read', side_effect=ConnectionResetError('private detail')):
                    response = await client.post(path, data=b'private audio', headers=headers)
                    self.assertEqual(408, response.status)
                response = await client.post(path, data=b'private audio', headers=headers)
                self.assertEqual(503, response.status)
                upstream = MagicMock()
                upstream.__aenter__.return_value = upstream
                upstream.status, upstream.headers, upstream.content_type = 503, {}, 'application/json'
                upstream.read = AsyncMock(side_effect=[ConnectionResetError('private detail'), b'{}'])
                service.upstream = AsyncMock(return_value=upstream)
                for _ in range(2):
                    response = await client.post(path, data=b'private audio', headers=headers)
                    self.assertEqual(503, response.status)
            lines = (root / 'access/phone-link.log').read_text().splitlines()
            self.assertEqual([_strip_timing_suffix(line.split(' ', 2)[2]) for line in lines], [
                'received ' + path, 'upload-failure receive-body ConnectionResetError', 'response 408',
                'received ' + path, 'upload-failure await-mac-headers TimeoutError', 'response 503',
                'received ' + path, 'upload-failure read-mac-response ConnectionResetError', 'response 503',
                'received ' + path, 'upload-failure mac-response HTTP503', 'response 503',
            ])

    async def test_chat_message_body_disconnect_logs_receive_body_stage_and_returns_408(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'access').mkdir()
            service = object.__new__(AccessService)
            service.data = root
            service.tunnel = Mock(enabled=True)
            service.store = Mock()
            service.store.authorized.return_value = True
            service.store.device_id.return_value = 'fixture-device'
            service.upstream = AsyncMock(side_effect=AssertionError('upstream must not be called when receive-body fails'))
            trace = '81173700-f778-4ab7-b309-05b42fe1417e'
            base_headers = {'X-MoMo-Connection-Attempt': trace, 'Authorization': 'Bearer private-token'}
            path = '/momo/v1/conversation/messages'
            async with TestClient(TestServer(public_application(service))) as client:
                with patch.object(web.Request, 'read', side_effect=ConnectionResetError('derp reset')):
                    r_json = await client.post(path, data=b'{"content":"photo"}', headers=base_headers)
                    self.assertEqual(408, r_json.status)
                    r_sse = await client.post(
                        path,
                        data=b'{"content":"photo"}',
                        headers={**base_headers, 'Accept': 'text/event-stream'},
                    )
                    self.assertEqual(408, r_sse.status)
            lines = (root / 'access/phone-link.log').read_text().splitlines()
            self.assertEqual([_strip_timing_suffix(line.split(' ', 2)[2]) for line in lines], [
                'received ' + path, 'upload-failure receive-body ConnectionResetError', 'response 408',
                'received ' + path, 'upload-failure receive-body ConnectionResetError', 'response 408',
            ])

    async def test_private_invitation_approval_and_receipt_keep_network_and_identity(self):
        await self.approval('tailscale')

    async def test_relay_invitation_approval_binds_encryption_code_and_identity(self):
        await self.approval('relay')

    async def approval(self, network):
        with tempfile.TemporaryDirectory() as directory:
            data = Path(directory)
            identity = dict(workspace_id='workspace', assistant_id='assistant', instance_id='instance')
            (data / 'connection.json').write_text(json.dumps(dict(identity, port=18885, base_url='http://127.0.0.1:18885')))
            (data / 'api-key').write_text('fixture-admin')
            service = AccessService(data)
            self.addCleanup(service.store.db.close)
            service.status = AsyncMock(return_value={})
            if network == 'relay':
                await service.tunnel.configure('relay', 'https://relay.example')
                service.tunnel.enabled = True
                service.provider.state.update(state='connected', endpoint='https://relay.example')
            else:
                await service.tunnel.start()
                service.provider.report({'state': 'connected', 'endpoint': 'http://100.64.0.1:8767'}, 1)
            control = web.Application(middlewares=[errors]); control.router.add_route('*', '/{tail:.*}', service.control)
            public = web.Application(middlewares=[errors]); public.router.add_route('*', '/{tail:.*}', service.public)
            admin = {'Authorization': 'Bearer fixture-admin'}
            phone = {'Authorization': 'Bearer ' + 'a' * 64, 'Host': 'untrusted.example'}
            async with TestClient(TestServer(control)) as local, TestClient(TestServer(public)) as remote:
                response = await local.post('/pair/invite', json={}, headers=admin)
                self.assertEqual(200, response.status)
                qr = json.loads(service.invitation['payload'])
                self.assertEqual(network, qr['network'])
                self.assertEqual(service.provider.state['endpoint'], qr['endpoint'])
                response = await remote.get('/v1/capabilities', headers=phone)
                self.assertEqual(401, response.status)
                response = await remote.post('/pair/requests', json={'invitation_id': qr['invitation_id'], 'name': 'Fixture'}, headers=phone)
                request = await response.json()
                self.assertEqual('pending', request['state'])
                response = await local.post('/pair/decide', json={'id': request['id'], 'allow': True}, headers=admin)
                self.assertEqual(200, response.status)
                response = await remote.get('/pair/requests/' + request['id'], headers=phone)
                receipt = await response.json()
                self.assertEqual('approved', receipt['state'])
                self.assertEqual(network, receipt['connection']['network'])
                if network == 'relay': self.assertEqual(qr['relay_code'], receipt['connection']['relay_code'])
                self.assertEqual(qr['endpoint'], receipt['connection']['base_url'])
                self.assertEqual(qr['endpoint'] + '/context', receipt['connection']['data_url'])
                self.assertEqual(identity, {key: receipt['connection'][key] for key in identity})
                self.assertNotIn('network', service.public_connection('http://127.0.0.1:18887'))
                self.assertNotIn('relay_code', service.public_connection('http://127.0.0.1:18887'))

    async def test_default_does_not_connect_or_probe_and_report_lease_expires(self):
        with tempfile.TemporaryDirectory() as directory:
            now = 100
            manager = TunnelLifecycle(directory, 8767, now=lambda: now)
            probe = AsyncMock(return_value=True)
            await manager.tick(probe)
            self.assertFalse(manager.enabled)
            self.assertIsInstance(manager.provider, EmbeddedTailscale)
            await manager.start()
            manager.provider.report({'state': 'connected', 'endpoint': 'http://100.64.0.1:8767'}, now)
            await manager.tick(probe)
            self.assertEqual('connected', manager.provider.state['state'])
            now += 30
            await manager.tick(probe)
            self.assertEqual('connected', manager.provider.state['state'])
            now += 16
            await manager.tick(probe)
            self.assertEqual('needs_setup', manager.provider.state['state'])
            self.assertIsNone(manager.provider.state['endpoint'])
            probe.assert_not_awaited()
            restored = TunnelLifecycle(directory, 8767)
            self.assertTrue(restored.enabled)
            self.assertEqual('needs_setup', restored.provider.state['state'])
            self.assertIsNone(restored.provider.state['endpoint'])

    def test_reports_only_accept_fixed_port_tailnet_ip_roots(self):
        provider = EmbeddedTailscale()
        for url in ['http://mac.tail123.ts.net', 'http://100.64.0.1:8767.evil.example',
                    'http://100.64.0.1:8767/path', 'https://user@mac.tail123.ts.net', 'https://example.com', 'http://100.128.0.1:8767', 'http://100.63.255.255:8767',
                    'http://127.0.0.1:8767', 'http://100.64.0.1:80', 'http://100.64.0.1:8767?key=secret', None]:
            with self.assertRaises(ValueError): provider.report({'state': 'connected', 'endpoint': url}, 1)
        self.assertIsNone(provider.state['endpoint'])
        provider.report({'state': 'connected', 'endpoint': 'http://100.64.0.1:8767'}, 1)
        provider.report({'state': 'needs_setup', 'error': '登录已过期'}, 2)
        self.assertIsNone(provider.state['endpoint'])
        self.assertEqual('登录已过期', provider.state['error'])

    async def test_access_server_streams_large_attachments_while_capping_standard_routes(self):
        import hashlib
        import io
        from aiohttp import ClientSession

        received_uploads = []

        async def upstream_upload(request):
            total = 0
            hasher = hashlib.sha256()
            async for chunk in request.content.iter_chunked(64 * 1024):
                total += len(chunk)
                hasher.update(chunk)
            digest = hasher.hexdigest()
            received_uploads.append((total, digest))
            return web.json_response({'asset_sha256': digest, 'byte_count': total, 'media_type': request.content_type})

        async def upstream_download(request):
            return web.Response(
                body=b'D' * (10 * 1024 * 1024),
                content_type='application/octet-stream',
                headers={'X-Content-Type-Options': 'nosniff'},
            )

        upstream_app = web.Application(client_max_size=64 * 1024 * 1024)
        upstream_app.router.add_post('/momo/v1/conversation/attachments', upstream_upload)
        upstream_app.router.add_get('/momo/v1/conversation/attachments/{sha}', upstream_download)

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'access').mkdir()
            async with TestServer(upstream_app) as upstream_srv:
                async with ClientSession() as session:
                    service = object.__new__(AccessService)
                    service.data = root
                    service.key = 'upstream-key'
                    service.connection = {
                        'assistant_id': 'a1',
                        'base_url': f'http://127.0.0.1:{upstream_srv.port}',
                        'data_url': f'http://127.0.0.1:{upstream_srv.port}',
                    }
                    service.session = session
                    service.tunnel = Mock(enabled=True)
                    service.store = Mock()
                    service.store.authorized.return_value = True
                    service.store.device_id.return_value = 'fixture-device'

                    auth = {'Authorization': 'Bearer phone-token'}
                    async with TestClient(TestServer(public_application(service))) as client:
                        # 1) 10 MiB binary upload (> 8 MiB standard cap) streams cleanly through access_server.
                        ten_mib = b'U' * (10 * 1024 * 1024)
                        async with client.post(
                            '/momo/v1/conversation/attachments',
                            headers={**auth, 'Content-Type': 'image/png', 'Idempotency-Key': 'op-10m'},
                            data=io.BytesIO(ten_mib),
                        ) as resp:
                            self.assertEqual(resp.status, 200)
                            body = await resp.json()
                            self.assertEqual(body['byte_count'], len(ten_mib))
                            self.assertEqual(body['asset_sha256'], hashlib.sha256(ten_mib).hexdigest())

                        # 2) 10 MiB binary download streams cleanly through access_server.
                        sha = hashlib.sha256(ten_mib).hexdigest()
                        async with client.get(f'/momo/v1/conversation/attachments/{sha}', headers=auth) as dl:
                            self.assertEqual(dl.status, 200)
                            self.assertEqual(dl.headers.get('X-Content-Type-Options'), 'nosniff')
                            self.assertEqual(len(await dl.read()), 10 * 1024 * 1024)

                        # 3) Standard JSON routes still reject > 8 MiB bodies with 413.
                        async with client.post(
                            '/momo/v1/conversation/messages',
                            headers={**auth, 'Content-Type': 'application/json'},
                            data=io.BytesIO(b'x' * (9 * 1024 * 1024)),
                        ) as big_json:
                            self.assertEqual(big_json.status, 413)

                    # 4) Unreachable upstream during attachment upload returns 503 unavailable (never 408 request_timeout).
                    import socket
                    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
                        probe.bind(('127.0.0.1', 0))
                        dead_port = probe.getsockname()[1]
                    service.connection = {
                        'assistant_id': 'a1',
                        'base_url': f'http://127.0.0.1:{dead_port}',
                        'data_url': f'http://127.0.0.1:{dead_port}',
                    }
                    async with TestClient(TestServer(public_application(service))) as dead_client:
                        async with dead_client.post(
                            '/momo/v1/conversation/attachments',
                            headers={**auth, 'Content-Type': 'image/png', 'Idempotency-Key': 'op-dead'},
                            data=b'\x89PNG\r\n\x1a\n',
                        ) as resp:
                            self.assertEqual(resp.status, 503)
                            payload = await resp.json()
                            self.assertEqual(payload['error']['code'], 'unavailable')

    async def test_access_server_tracks_inbound_goodput_and_times_out_stalled_bodies(self):
        import asyncio
        from aiohttp import ClientSession

        async def upstream_ok(request):
            if request.method == 'POST':
                async for _ in request.content.iter_chunked(64 * 1024):
                    pass
            return web.json_response({'ok': True})

        upstream_app = web.Application()
        upstream_app.router.add_get('/v1/capabilities', upstream_ok)
        upstream_app.router.add_post('/v1/audio/chunks', upstream_ok)
        upstream_app.router.add_post('/momo/v1/conversation/attachments', upstream_ok)
        upstream_app.router.add_post('/momo/v1/conversation/work/{tail:.*}', upstream_ok)

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'access').mkdir()
            async with TestServer(upstream_app) as upstream_srv:
                async with ClientSession() as session:
                    service = object.__new__(AccessService)
                    service.data = root
                    service.key = 'upstream-key'
                    service.port = 8767
                    service.connection = {
                        'workspace_id': 'w1',
                        'assistant_id': 'a1',
                        'instance_id': 'i1',
                        'base_url': f'http://127.0.0.1:{upstream_srv.port}',
                        'data_url': f'http://127.0.0.1:{upstream_srv.port}',
                    }
                    service.session = session
                    service.tunnel = Mock(enabled=True, backup_relay=None, backup_relay_enabled=False)
                    service.tunnel.provider = Mock(state={'state': 'connected', 'endpoint': 'http://100.64.0.1:8767'})
                    service.tunnel.backup_relay_state.return_value = {'enabled': False}
                    service.store = Mock()
                    service.store.authorized.return_value = True
                    service.store.device_id.return_value = 'fixture-device'
                    service.store.devices.return_value = []
                    service.invitation = None
                    service.paired_device_id = None
                    service.rtc = Mock()
                    service.rtc.status.return_value = {'active': False}
                    service.last_stall = None
                    service.runtime_epoch = 'epoch-test'
                    service.last_tailnet_goodput_mono = None
                    service.body_read_idle_timeout = 0.25

                    auth = {'Authorization': 'Bearer phone-token'}
                    async with TestClient(TestServer(public_application(service))) as client:
                        # 1) Relay/loopback traffic (no Tailscale X-Forwarded-For), unauthenticated /pair/identity,
                        #    and spoofed non-Tailscale rightmost X-Forwarded-For MUST NEVER contaminate Tailnet goodput.
                        async with client.get('/v1/capabilities', headers=auth) as resp:
                            self.assertEqual(resp.status, 200)
                        self.assertIsNone(service.last_tailnet_goodput_mono)

                        async with client.get('/pair/identity', headers={'X-Forwarded-For': '100.118.16.18'}) as resp:
                            self.assertEqual(resp.status, 200)
                        self.assertIsNone(service.last_tailnet_goodput_mono)

                        async with client.get(
                            '/v1/capabilities',
                            headers={**auth, 'X-Forwarded-For': '100.118.16.18, 203.0.113.5'},
                        ) as resp:
                            self.assertEqual(resp.status, 200)
                        self.assertIsNone(service.last_tailnet_goodput_mono)
                        status_before = await service.status()
                        self.assertIsNone(status_before['tailnet_goodput_age_s'])

                        # 2) Authenticated Tailscale request (including IPv4-mapped IPv6) updates
                        #    tailnet_goodput_age_s and respects forward wall-clock sleep elapsed time.
                        async with client.get(
                            '/v1/capabilities',
                            headers={**auth, 'X-Forwarded-For': '::ffff:100.118.16.18'},
                        ) as resp:
                            self.assertEqual(resp.status, 200)
                        self.assertIsNotNone(service.last_tailnet_goodput_mono)
                        status_after = await service.status()
                        self.assertIsNotNone(status_after['tailnet_goodput_age_s'])
                        self.assertGreaterEqual(status_after['tailnet_goodput_age_s'], 0.0)
                        self.assertLess(status_after['tailnet_goodput_age_s'], 5.0)
                        # Simulate macOS system sleep where mach_absolute_time pauses while wall clock advances 1h.
                        service.last_tailnet_goodput_wall -= 3600.0
                        status_post_sleep = await service.status()
                        self.assertGreaterEqual(status_post_sleep['tailnet_goodput_age_s'], 3599.0)

                        # 3) Stalled POST bodies on BOTH standard routes and streaming attachment uploads
                        #    return HTTP 408 with Connection: close promptly (no 10s aiohttp lingering drain).
                        async def stalled_body():
                            yield b'partial-payload'
                            await asyncio.sleep(5.0)
                            yield b'never-arrives'

                        t_start = asyncio.get_running_loop().time()
                        async with client.post(
                            '/context/v1/audio/chunks',
                            headers={**auth, 'Content-Type': 'application/octet-stream'},
                            data=stalled_body(),
                        ) as resp:
                            self.assertEqual(resp.status, 408)
                            self.assertEqual(resp.headers.get('Connection', '').lower(), 'close')
                            body = await resp.json()
                            self.assertEqual(body['error']['code'], 'request_timeout')
                        self.assertLess(asyncio.get_running_loop().time() - t_start, 2.0)

                        async with client.post(
                            '/momo/v1/conversation/attachments',
                            headers={**auth, 'Content-Type': 'image/png', 'Idempotency-Key': 'op-stalled'},
                            data=stalled_body(),
                        ) as resp:
                            self.assertEqual(resp.status, 408)
                            self.assertEqual(resp.headers.get('Connection', '').lower(), 'close')
                            body = await resp.json()
                            self.assertEqual(body['error']['code'], 'request_timeout')

                        # 4) Dynamic prefix routes log only static prefix tokens (never work/card IDs or unauth paths).
                        attempt_id = '11111111-2222-3333-4444-555555555555'
                        async with client.post(
                            '/momo/v1/conversation/work/choice:msg-1:secret-card/dismiss-attention',
                            headers={**auth, 'X-MoMo-Connection-Attempt': attempt_id},
                            json={'operation_id': '22222222-3333-4444-5555-666666666666'},
                        ) as resp:
                            self.assertEqual(resp.status, 200)
                        phone_log = (root / 'access/phone-link.log').read_text(encoding='utf-8')
                        self.assertIn(f'{attempt_id} received /momo/v1/conversation/work/*', phone_log)
                        self.assertNotIn('secret-card', phone_log)

if __name__ == '__main__': unittest.main()

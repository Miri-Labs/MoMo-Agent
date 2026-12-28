import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'Apps/MacApp/Access'))
from access_server import AccessService
from relay_access import RelayTunnel
from tunnel import TunnelLifecycle


class RelayTests(unittest.IsolatedAsyncioTestCase):
    async def test_default_switch_restart_and_identity(self):
        with tempfile.TemporaryDirectory() as directory:
            manager = TunnelLifecycle(directory, 8767, native_relay=True)
            self.assertEqual('embedded', manager.provider.state['mode'])
            await manager.configure('relay', 'https://relay.example', 'registration-secret')
            code = manager.provider.code
            manager.enabled = True; manager.persist()
            restored = TunnelLifecycle(directory, 8767, native_relay=True)
            self.assertEqual(code, restored.provider.code)
            self.assertEqual('registration-secret', restored.provider.registration_key)
            self.assertNotIn('registration-secret', json.dumps(restored.provider.state))
            self.assertNotIn(code, json.dumps(restored.provider.state))
            self.assertEqual(0o600, manager.file.stat().st_mode & 0o777)
            await restored.configure('embedded')
            await restored.configure('relay', 'https://relay.example')
            self.assertEqual(code, restored.provider.code)
            restored.provider.state['state'] = 'needs_setup'
            restored.provider.start = AsyncMock()
            restored.enabled = True
            await restored.tick(AsyncMock())
            restored.provider.start.assert_not_awaited()

    async def test_invalid_configuration_preserves_previous_route(self):
        with tempfile.TemporaryDirectory() as directory:
            manager = TunnelLifecycle(directory, 8767, native_relay=True)
            previous = manager.provider
            for address in ['http://relay.example', 'http://127.0.0.1:8787', 'https://relay.example/path', 'https://u:p@relay.example']:
                with self.assertRaises(ValueError): await manager.configure('relay', address)
                self.assertIs(previous, manager.provider)

    async def test_native_report_updates_state_and_rejects_invalid_states(self):
        with tempfile.TemporaryDirectory() as directory:
            tunnel = RelayTunnel(Path(directory), 8767, 'https://relay.example', 'secret')
            await tunnel.start()
            self.assertEqual('starting', tunnel.state['state'])
            tunnel.report({'state': 'connected', 'reconnect_count': 2, 'active_rooms': 1, 'connected_since': 123.0})
            self.assertEqual('connected', tunnel.state['state'])
            self.assertEqual('https://relay.example', tunnel.state['endpoint'])
            self.assertEqual(2, tunnel.state['reconnect_count'])
            self.assertEqual(123.0, tunnel.state['connected_since'])
            self.assertEqual(1, tunnel.state['active_rooms'])
            # Non-connected states must clear connected_since; invalid/bool/negative counters must fall back safely.
            tunnel.report({'state': 'reconnecting', 'reconnect_count': -5, 'active_rooms': True, 'connected_since': 999.0})
            self.assertEqual('reconnecting', tunnel.state['state'])
            self.assertEqual(2, tunnel.state['reconnect_count'])
            self.assertEqual(0, tunnel.state['active_rooms'])
            self.assertIsNone(tunnel.state['connected_since'])
            tunnel.report({'state': 'connected', 'reconnect_count': 'bad', 'active_rooms': 'bad', 'connected_since': True})
            self.assertEqual(2, tunnel.state['reconnect_count'])
            self.assertEqual(0, tunnel.state['active_rooms'])
            self.assertIsNone(tunnel.state['connected_since'])
            with self.assertRaises(ValueError):
                tunnel.report({'state': 'bogus'})

    async def test_access_service_emits_distinct_runtime_epoch(self):
        with tempfile.TemporaryDirectory() as directory:
            data = Path(directory)
            (data / 'connection.json').write_text(json.dumps({
                'workspace_id': '00000000-0000-0000-0000-000000000001',
                'assistant_id': '00000000-0000-0000-0000-000000000002',
                'instance_id': '00000000-0000-0000-0000-000000000003',
                'port': 8765,
                'base_url': 'http://127.0.0.1:8765',
                'data_url': 'http://127.0.0.1:8766',
            }))
            (data / 'api-key').write_text('secret-api-key')
            svc1 = AccessService(data, native_relay=True)
            svc2 = AccessService(data, native_relay=True)
            try:
                meta1 = svc1.connection_metadata()
                meta2 = svc2.connection_metadata()
                self.assertRegex(meta1['runtime_epoch'], r'^[0-9a-f]{16}$')
                self.assertRegex(meta2['runtime_epoch'], r'^[0-9a-f]{16}$')
                self.assertNotEqual(meta1['runtime_epoch'], meta2['runtime_epoch'])
            finally:
                svc1.store.db.close()
                svc2.store.db.close()

    async def test_concurrent_backup_relay_persists_and_advertises_in_connection_metadata(self):
        with tempfile.TemporaryDirectory() as directory:
            data = Path(directory)
            (data / 'connection.json').write_text(json.dumps({
                'workspace_id': '00000000-0000-0000-0000-000000000001',
                'assistant_id': '00000000-0000-0000-0000-000000000002',
                'instance_id': '00000000-0000-0000-0000-000000000003',
                'port': 8765,
                'base_url': 'http://127.0.0.1:8765',
                'data_url': 'http://127.0.0.1:8766',
            }))
            (data / 'api-key').write_text('secret-api-key')
            svc = AccessService(data, native_relay=True)
            try:
                self.assertEqual(svc.tunnel.provider.state['mode'], 'embedded')
                await svc.tunnel.configure_backup_relay('https://backup-relay.example', 'backup-key')
                backup_code = svc.tunnel.backup_relay.code
                svc.tunnel.provider.state.update(state='connected', endpoint='http://100.64.0.2:8767')
                svc.tunnel.backup_relay.state.update(state='connected', endpoint='https://backup-relay.example')
                eps = svc.connection_metadata().get('direct_endpoints', [])
                self.assertEqual(len(eps), 2)
                self.assertEqual(eps[0]['network'], 'tailscale')
                self.assertEqual(eps[1]['network'], 'relay')
                self.assertEqual(eps[1]['relay_code'], backup_code)

                svc2 = AccessService(data, native_relay=True)
                try:
                    self.assertEqual(svc2.tunnel.backup_relay.code, backup_code)
                    self.assertEqual(svc2.tunnel.backup_relay.registration_key, 'backup-key')
                    await svc2.tunnel.configure_backup_relay('https://backup-relay.example/', '')
                    self.assertEqual(svc2.tunnel.backup_relay.registration_key, 'backup-key')
                    await svc2.tunnel.shutdown()
                    await svc2.tunnel.configure_backup_relay(None)
                    self.assertIsNone(svc2.tunnel.backup_relay)
                finally:
                    svc2.store.db.close()
            finally:
                await svc.tunnel.stop()
                svc.store.db.close()


if __name__ == '__main__': unittest.main()

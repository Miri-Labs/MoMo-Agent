"""End-to-end integration test: Go Deploy/relay server registration, plaintext-403, and bad-key rejection.
Full E2EE streaming/upload/wake/preemption between Swift NativeRelayHost <-> Go Deploy/relay <-> Swift RelayTransport
is tested natively in `RelayTests.swift` and `Tests/Support/test-network-chaos.py`."""
import asyncio
import hashlib
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import tempfile
import unittest

from aiohttp import ClientSession, WSMsgType

REPO_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / 'Apps/MacApp/Access'))
from relay_crypto import routing_token


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(('127.0.0.1', 0))
        return s.getsockname()[1]


class DeployRelayServerE2ETests(unittest.IsolatedAsyncioTestCase):
    async def test_go_relay_registration_bad_key_and_plaintext_rejection(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            binary = tmp / 'momo-relay'
            build = subprocess.run(['go', 'build', '-o', str(binary), '.'], cwd=str(REPO_ROOT / 'Deploy/relay'),
                                   capture_output=True, text=True, check=False)
            self.assertEqual(build.returncode, 0, f'go build failed: {build.stderr}')
            relay_port = free_port()
            reg_key = 'e2e-relay-registration-secret'
            relay_proc = await asyncio.create_subprocess_exec(
                str(binary),
                env={**os.environ, 'BIND_ADDR': f'127.0.0.1:{relay_port}', 'RELAY_REGISTRATION_KEY': reg_key},
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
            )
            relay_url = f'http://127.0.0.1:{relay_port}'
            try:
                async with ClientSession() as session:
                    async with asyncio.timeout(5):
                        while True:
                            try:
                                async with session.get(relay_url + '/healthz') as r:
                                    if r.status == 200: break
                            except OSError: pass
                            await asyncio.sleep(0.03)

                    code = secrets.token_urlsafe(32)
                    rt = routing_token(code)
                    th = hashlib.sha256(rt.encode()).hexdigest()

                    # Bad key closes agent socket with 4003.
                    async with session.ws_connect(f'ws://127.0.0.1:{relay_port}/agent?th={th}') as bad_ws:
                        await bad_ws.send_json({'t': 'register', 'tokenHash': th, 'name': 'Test', 'key': 'wrong'})
                        msg = await asyncio.wait_for(bad_ws.receive(), 3)
                        self.assertIn(msg.type, (WSMsgType.CLOSE, WSMsgType.CLOSED))
                        self.assertEqual(bad_ws.close_code, 4003)

                    # Valid registration succeeds and plaintext HTTP /c/<rt>/... is refused with 403.
                    async with session.ws_connect(f'ws://127.0.0.1:{relay_port}/agent?th={th}') as agent_ws:
                        await agent_ws.send_json({'t': 'register', 'tokenHash': th, 'name': 'Test', 'key': reg_key})
                        reg = await asyncio.wait_for(agent_ws.receive_json(), 3)
                        self.assertEqual(reg.get('t'), 'registered')
                        async with session.get(f'{relay_url}/c/{rt}/v1/capabilities') as r:
                            self.assertEqual(r.status, 403)
            finally:
                if relay_proc.returncode is None:
                    relay_proc.terminate()
                    await relay_proc.wait()


if __name__ == '__main__':
    unittest.main()

"""End-to-end integration test: real Go Deploy/relay server + Python RelayTunnel + E2EE client."""
import asyncio
import base64
import hashlib
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import unittest

from aiohttp import ClientSession, WSMsgType, web
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

REPO_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / 'Apps/MacApp/Access'))
from relay_access import RelayTunnel
from relay_crypto import routing_token


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(('127.0.0.1', 0))
        return s.getsockname()[1]


def b64u(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).decode().rstrip('=')


class ClientE2EE:
    """Minimal P-256 ECDH + AES-256-GCM initiator matching RelayTransport.swift."""

    def __init__(self, code: str):
        self.code = code
        self.priv = ec.generate_private_key(ec.SECP256R1())
        self.pub = self.priv.public_key().public_bytes(Encoding.X962, PublicFormat.UncompressedPoint)
        self.nonce = os.urandom(16)
        self.c2s = None
        self.s2c = None
        self.tx_seq = 0
        self.rx_seq = 0

    def hello(self) -> dict:
        return dict(t='hi', epk=b64u(self.pub), n=b64u(self.nonce))

    def accept(self, srv: dict) -> dict:
        srv_pub = base64.urlsafe_b64decode(srv['epk'] + '===')
        srv_n = base64.urlsafe_b64decode(srv['n'] + '===')
        shared = self.priv.exchange(ec.ECDH(), ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), srv_pub))
        transcript = hashlib.sha256(b'relay-e2e/v1' + self.pub + srv_pub + self.nonce + srv_n).digest()
        ci = HKDF(algorithm=hashes.SHA256(), length=32, salt=self.code.encode(), info=b'confirm-i|' + transcript).derive(shared)
        self.c2s = HKDF(algorithm=hashes.SHA256(), length=32, salt=self.code.encode(), info=b'c2s|' + transcript).derive(shared)
        self.s2c = HKDF(algorithm=hashes.SHA256(), length=32, salt=self.code.encode(), info=b's2c|' + transcript).derive(shared)
        return dict(t='ok', ci=b64u(ci))

    def seal(self, obj: dict) -> bytes:
        iv = bytes(4) + self.tx_seq.to_bytes(8, 'big')
        self.tx_seq += 1
        return iv + AESGCM(self.c2s).encrypt(iv, json.dumps(obj).encode(), None)

    def open(self, wire: bytes) -> dict:
        iv, ct = wire[:12], wire[12:]
        seq = int.from_bytes(iv[4:], 'big')
        if seq != self.rx_seq:
            raise ValueError(f'Unexpected sequence {seq} != {self.rx_seq}')
        self.rx_seq += 1
        return json.loads(AESGCM(self.s2c).decrypt(iv, ct, None))


class DeployRelayServerE2ETests(unittest.IsolatedAsyncioTestCase):
    async def test_go_relay_with_python_tunnel_e2ee_sse_chunked_upload_and_wake(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            tmp = Path(tmpdir)
            binary = tmp / 'momo-relay'
            build = subprocess.run(
                ['go', 'build', '-o', str(binary), '.'],
                cwd=str(REPO_ROOT / 'Deploy/relay'),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(build.returncode, 0, f'go build failed: {build.stderr}')

            relay_port = free_port()
            reg_key = 'e2e-relay-registration-secret'
            relay_proc = await asyncio.create_subprocess_exec(
                str(binary),
                env={
                    **os.environ,
                    'BIND_ADDR': f'127.0.0.1:{relay_port}',
                    'RELAY_REGISTRATION_KEY': reg_key,
                },
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
            )

            # Local mock Mac HTTP backend (stands in for access_server public port).
            received_uploads = []
            sse_cancelled = asyncio.Event()

            async def handle_capabilities(request):
                return web.json_response({'ok': True, 'via': 'deploy-relay-e2e'})

            async def handle_upload(request):
                body = await request.read()
                digest = hashlib.sha256(body).hexdigest()
                received_uploads.append((len(body), digest))
                return web.json_response({'bytes': len(body), 'sha256': digest}, status=201)

            async def handle_sse(request):
                resp = web.StreamResponse(headers={'Content-Type': 'text/event-stream'})
                await resp.prepare(request)
                try:
                    await resp.write(b'data: {"seq":1}\n\n')
                    await resp.write(b'data: {"seq":2}\n\n')
                    for _ in range(100):
                        await asyncio.sleep(0.05)
                        await resp.write(b': keepalive\n\n')
                except (asyncio.CancelledError, ConnectionResetError, OSError):
                    sse_cancelled.set()
                return resp

            backend_app = web.Application(client_max_size=9 * 1024 * 1024)
            backend_app.router.add_get('/v1/capabilities', handle_capabilities)
            backend_app.router.add_post('/context/v1/audio/chunks', handle_upload)
            backend_app.router.add_get('/momo/v1/conversation/subscribe', handle_sse)
            backend_port = free_port()
            runner = web.AppRunner(backend_app, access_log=None)
            await runner.setup()
            await web.TCPSite(runner, '127.0.0.1', backend_port).start()

            relay_url = f'http://127.0.0.1:{relay_port}'
            tunnel = RelayTunnel(tmp, backend_port, relay_url, reg_key, _allow_loopback=True)

            try:
                # Wait for Go relay /healthz.
                async with ClientSession() as session:
                    async with asyncio.timeout(5):
                        while True:
                            try:
                                async with session.get(relay_url + '/healthz') as r:
                                    if r.status == 200:
                                        break
                            except OSError:
                                pass
                            await asyncio.sleep(0.03)

                    await tunnel.start()
                    async with asyncio.timeout(5):
                        while tunnel.state['state'] != 'connected':
                            await asyncio.sleep(0.02)

                    rt = routing_token(tunnel.code)

                    # 1) Plaintext HTTP request must be rejected with 403.
                    async with session.get(f'{relay_url}/c/{rt}/v1/capabilities') as r:
                        self.assertEqual(r.status, 403)

                    # 2) Open E2EE WebSocket room and perform real P-256 ECDH handshake.
                    ws_url = f'ws://127.0.0.1:{relay_port}/c/{rt}/__alma_e2e__'
                    async with session.ws_connect(ws_url, max_msg_size=1024 * 1024) as ws:
                        client = ClientE2EE(tunnel.code)
                        await ws.send_str(json.dumps(client.hello()))
                        srv_msg = await asyncio.wait_for(ws.receive(), 5)
                        self.assertEqual(srv_msg.type, WSMsgType.TEXT)
                        await ws.send_str(json.dumps(client.accept(json.loads(srv_msg.data))))

                        async def recv_frame():
                            m = await asyncio.wait_for(ws.receive(), 5)
                            self.assertEqual(m.type, WSMsgType.BINARY)
                            return client.open(m.data)

                        # 3) Simple GET /v1/capabilities.
                        await ws.send_bytes(client.seal(dict(t='hreq', id='cap-1', method='GET', path='/v1/capabilities', headers={})))
                        hres = await recv_frame()
                        self.assertEqual(hres['t'], 'hres')
                        self.assertEqual(hres['status'], 200)
                        body_chunks = []
                        while True:
                            f = await recv_frame()
                            if f['t'] == 'hchunk':
                                body_chunks.append(base64.b64decode(f['b']))
                            elif f['t'] == 'hend':
                                break
                        self.assertEqual(json.loads(b''.join(body_chunks))['via'], 'deploy-relay-e2e')

                        # 4) 1.2 MiB chunked E2EE upload over /context/v1/audio/chunks.
                        payload = bytes((i * 73 + 17) & 0xFF for i in range(1_250_000))
                        expected_sha = hashlib.sha256(payload).hexdigest()
                        await ws.send_bytes(client.seal(dict(
                            t='hreq_start', id='upload-1', method='POST',
                            path='/context/v1/audio/chunks',
                            headers={'Content-Type': 'application/octet-stream'},
                        )))
                        step = 48 * 1024
                        for off in range(0, len(payload), step):
                            await ws.send_bytes(client.seal(dict(
                                t='hreq_chunk', id='upload-1',
                                b=base64.b64encode(payload[off:off + step]).decode(),
                            )))
                        await ws.send_bytes(client.seal(dict(t='hreq_end', id='upload-1')))

                        up_res = await recv_frame()
                        self.assertEqual(up_res['t'], 'hres')
                        self.assertEqual(up_res['status'], 201)
                        up_body = []
                        while True:
                            f = await recv_frame()
                            if f['t'] == 'hchunk':
                                up_body.append(base64.b64decode(f['b']))
                            elif f['t'] == 'hend':
                                break
                        up_json = json.loads(b''.join(up_body))
                        self.assertEqual(up_json['bytes'], len(payload))
                        self.assertEqual(up_json['sha256'], expected_sha)
                        self.assertEqual(received_uploads, [(len(payload), expected_sha)])

                        # 5) Multiplexed SSE stream + hcancel without breaking sibling RPCs.
                        await ws.send_bytes(client.seal(dict(
                            t='hreq', id='sse-1', method='GET', path='/momo/v1/conversation/subscribe?after=0', headers={},
                        )))
                        sse_head = await recv_frame()
                        self.assertEqual(sse_head['t'], 'hres')
                        self.assertEqual(sse_head['status'], 200)
                        sse_chunk = await recv_frame()
                        self.assertEqual(sse_chunk['t'], 'hchunk')
                        self.assertIn(b'"seq":1', base64.b64decode(sse_chunk['b']))
                        await ws.send_bytes(client.seal(dict(t='hcancel', id='sse-1')))

                        # Sibling RPC on the same room still works cleanly after hcancel.
                        await ws.send_bytes(client.seal(dict(t='hreq', id='cap-2', method='GET', path='/v1/capabilities', headers={})))
                        got_cap2 = False
                        for _ in range(10):
                            f = await recv_frame()
                            if f.get('id') == 'cap-2' and f['t'] == 'hend':
                                got_cap2 = True
                                break
                        self.assertTrue(got_cap2)

                    # 6) RelayTunnel.wake() immediately drops & re-establishes the agent socket.
                    before_reconnects = tunnel.state['reconnect_count']
                    await tunnel.wake()
                    async with asyncio.timeout(5):
                        while not (tunnel.state['state'] == 'connected' and tunnel.state['reconnect_count'] > before_reconnects):
                            await asyncio.sleep(0.02)
                    self.assertEqual(tunnel.state['state'], 'connected')
            finally:
                await tunnel.stop()
                await runner.cleanup()
                if relay_proc.returncode is None:
                    relay_proc.terminate()
                    await relay_proc.wait()


if __name__ == '__main__':
    unittest.main()

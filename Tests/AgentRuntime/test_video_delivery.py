"""End-to-end tests for MoMo video delivery, poster/duration extraction, Content-Type sniffing, and HTTP Range streaming."""
import asyncio
import base64
import hashlib
import json
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from aiohttp import ClientSession, web

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / "Apps/MacApp/Runtime"))
sys.path.insert(0, str(REPO / "Apps/MacApp/Access"))

from access_server import AccessService
from conversation_store import (
    _generate_video_preview_and_duration,
    _probe_iso_bmff_duration,
    collect_deliverable_attachments,
    externalize_attachments,
    sniff_attachment_media_type,
)
from rtc_transport import permitted_route
from superagent_gateway import SuperAgentGateway


def _box(btype: bytes, payload: bytes) -> bytes:
    return struct.pack(">I4s", 8 + len(payload), btype) + payload


def _make_minimal_mp4(*, brand: bytes = b"mp42", timescale: int = 1000, duration: int = 7500, version: int = 0, moov_after_mdat: bool = False) -> bytes:
    ftyp = _box(b"ftyp", brand + struct.pack(">I", 0) + brand + b"isom")
    if version == 0:
        mvhd_payload = struct.pack(">B3sIIII", 0, b"\x00\x00\x00", 0, 0, timescale, duration) + (b"\x00" * 80)
    else:
        mvhd_payload = struct.pack(">B3sQQIQ", 1, b"\x00\x00\x00", 0, 0, timescale, duration) + (b"\x00" * 80)
    moov = _box(b"moov", _box(b"mvhd", mvhd_payload))
    mdat = _box(b"mdat", b"\x11\x22\x33\x44" * 64)
    return ftyp + ((mdat + moov) if moov_after_mdat else (moov + mdat))


class VideoDeliveryUnitTests(unittest.TestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.root = Path(td.name)
        self.workspace = self.root / "workspace"
        self.ticket = self.workspace / "ticket-vid"
        self.assets = self.root / "assets"
        self.ticket.mkdir(parents=True)
        self.assets.mkdir(parents=True)

    def test_sniff_attachment_media_type_recognizes_video_and_binary_containers(self):
        cases = [
            ("mp4", _make_minimal_mp4(brand=b"mp42"), "video/mp4"),
            ("mov", _make_minimal_mp4(brand=b"qt  "), "video/quicktime"),
            ("m4v", _make_minimal_mp4(brand=b"M4V "), "video/x-m4v"),
            ("webm", b"\x1a\x45\xdf\xa3\x93\x42\x82\x84webm\x42\x87\x81\x02", "video/webm"),
            ("png", b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR", "image/png"),
            ("jpg", b"\xff\xd8\xff\xe0\x00\x10JFIF", "image/jpeg"),
            ("pdf", b"%PDF-1.7\n", "application/pdf"),
            ("mp3-sync", b"\xff\xfb\x90\x00" + b"\x00" * 16, "audio/mpeg"),
            ("utf16-bom-not-mp3", b"\xff\xfeH\x00i\x00", "application/octet-stream"),
            ("empty-file", b"", "application/octet-stream"),
            ("tight-ftyp-no-next-box-leak", _box(b"ftyp", b"xxxx\x00\x00\x00\x00") + _box(b"free", b"qt  mp42"), "application/octet-stream"),
            ("unknown", b"plain-bytes-without-magic", "application/octet-stream"),
        ]
        for label, payload, expected in cases:
            with self.subTest(label=label):
                p = self.assets / hashlib.sha256(payload).hexdigest()
                p.write_bytes(payload)
                self.assertEqual(sniff_attachment_media_type(p), expected)

    def test_iso_bmff_duration_probe_supports_v0_v1_and_trailing_moov(self):
        for label, kwargs, expected in [
            ("v0-faststart", dict(timescale=1000, duration=7500, version=0, moov_after_mdat=False), 7.5),
            ("v1-64bit", dict(timescale=600, duration=36000, version=1, moov_after_mdat=False), 60.0),
            ("moov-after-mdat", dict(timescale=1000, duration=12300, version=0, moov_after_mdat=True), 12.3),
            ("v0-undetermined-sentinel", dict(timescale=90000, duration=0xFFFFFFFF, version=0, moov_after_mdat=False), None),
            ("v1-undetermined-sentinel", dict(timescale=90000, duration=0xFFFFFFFFFFFFFFFF, version=1, moov_after_mdat=False), None),
        ]:
            with self.subTest(label=label):
                p = self.root / f"{label}.mp4"
                p.write_bytes(_make_minimal_mp4(**kwargs))
                self.assertEqual(_probe_iso_bmff_duration(p), expected)

    def test_collect_deliverables_supports_mp4_mov_m4v_webm_with_duration_fallback(self):
        cases = [
            ("demo.mp4", _make_minimal_mp4(brand=b"mp42", duration=4200), "video/mp4", 4.2),
            ("clip.mov", _make_minimal_mp4(brand=b"qt  ", duration=9800), "video/quicktime", 9.8),
            ("reel.m4v", _make_minimal_mp4(brand=b"M4V ", duration=3100), "video/x-m4v", 3.1),
            ("anim.webm", b"\x1a\x45\xdf\xa3\x93\x42\x82\x84webm" + b"\x00" * 64, "video/webm", None),
        ]
        # Force fallback path (no ffprobe/ffmpeg) to ensure pure-Python ISO BMFF duration works anywhere.
        with patch("conversation_store._find_media_binary", return_value=None):
            for name, payload, expected_mime, expected_dur in cases:
                with self.subTest(name=name):
                    (self.ticket / name).write_bytes(payload)
                    items = collect_deliverable_attachments(
                        f"附件：`{name}`",
                        allowed_roots=[self.workspace],
                        extra_dirs=[self.ticket],
                        asset_directory=self.assets,
                    )
                    self.assertIsNotNone(items)
                    self.assertEqual(len(items), 1)
                    item = items[0]
                    self.assertEqual(item["kind"], "document")
                    self.assertEqual(item["media_type"], expected_mime)
                    self.assertEqual(item["asset_sha256"], hashlib.sha256(payload).hexdigest())
                    self.assertEqual(item.get("duration_seconds"), expected_dur)

    def test_real_mp4_poster_and_duration_with_ffmpeg_and_native_fallback(self):
        if not shutil.which("ffmpeg"):
            self.skipTest("ffmpeg not available")
        mp4 = self.ticket / "real-sample.mp4"
        subprocess.run(
            [
                "ffmpeg", "-y", "-v", "error",
                "-f", "lavfi", "-i", "testsrc=duration=1.6:size=320x240:rate=15",
                "-c:v", "libx264", "-pix_fmt", "yuv420p", "-movflags", "+faststart",
                str(mp4),
            ],
            check=True,
        )
        self.assertEqual(sniff_attachment_media_type(mp4), "video/mp4")
        poster, dur = _generate_video_preview_and_duration(mp4)
        self.assertIsNotNone(poster)
        self.assertTrue(poster.startswith(b"\xff\xd8\xff"))
        self.assertLessEqual(len(poster), 64_000)
        self.assertIsNotNone(dur)
        self.assertGreaterEqual(dur, 1.4)
        self.assertLessEqual(dur, 1.8)

        # Verify pure-Python duration + macOS qlmanage poster fallback when ffmpeg/ffprobe are absent.
        real_find = __import__("conversation_store")._find_media_binary
        def _without_ffmpeg(name: str):
            return None if name in ("ffmpeg", "ffprobe") else real_find(name)

        with patch("conversation_store._find_media_binary", side_effect=_without_ffmpeg):
            fb_poster, fb_dur = _generate_video_preview_and_duration(mp4)
        self.assertIsNotNone(fb_dur)
        self.assertGreaterEqual(fb_dur, 1.4)
        self.assertLessEqual(fb_dur, 1.8)
        if sys.platform == "darwin" and shutil.which("qlmanage"):
            self.assertIsNotNone(fb_poster)
            self.assertTrue(fb_poster.startswith(b"\xff\xd8\xff"))
            self.assertLessEqual(len(fb_poster), 64_000)

    def test_externalize_attachments_backfills_video_duration(self):
        payload = _make_minimal_mp4(brand=b"mp42", duration=5500)
        raw_items = [{
            "id": "11111111-1111-4111-8111-111111111111",
            "name": "clip.mp4",
            "kind": "document",
            "media_type": "video/mp4",
            "byte_count": len(payload),
            "data": base64.b64encode(payload).decode("ascii"),
        }]
        with patch("conversation_store._find_media_binary", return_value=None):
            updated, changed = externalize_attachments(raw_items, self.assets)
        self.assertTrue(changed)
        self.assertNotIn("data", updated[0])
        self.assertEqual(updated[0]["asset_sha256"], hashlib.sha256(payload).hexdigest())
        self.assertEqual(updated[0]["duration_seconds"], 5.5)

        # When preview is already provided, externalize_attachments must not invoke ffmpeg/qlmanage.
        already_has_preview = [{
            "id": "22222222-2222-4222-8222-222222222222",
            "name": "clip2.mp4",
            "kind": "document",
            "media_type": "video/mp4",
            "byte_count": len(payload),
            "data": base64.b64encode(payload).decode("ascii"),
            "preview": base64.b64encode(b"\xff\xd8\xff\xd9").decode("ascii"),
        }]
        looked_up: list[str] = []
        def _record_find(name: str):
            looked_up.append(name)
            return None
        with patch("conversation_store._find_media_binary", side_effect=_record_find):
            updated2, changed2 = externalize_attachments(already_has_preview, self.assets)
        self.assertTrue(changed2)
        self.assertEqual(updated2[0]["duration_seconds"], 5.5)
        self.assertNotIn("ffmpeg", looked_up)
        self.assertNotIn("qlmanage", looked_up)

    def test_permitted_route_allows_head_and_get_on_attachment_digest(self):
        digest = "a" * 64
        self.assertEqual(permitted_route("GET", f"/momo/v1/conversation/attachments/{digest}"), (f"/momo/v1/conversation/attachments/{digest}", False, False))
        self.assertEqual(permitted_route("HEAD", f"/momo/v1/conversation/attachments/{digest}"), (f"/momo/v1/conversation/attachments/{digest}", False, False))
        self.assertIsNone(permitted_route("DELETE", f"/momo/v1/conversation/attachments/{digest}"))
        self.assertIsNone(permitted_route("HEAD", "/momo/v1/conversation/attachments/not-a-digest"))


class VideoRangeStreamingIntegrationTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self._td = tempfile.TemporaryDirectory()
        self.data = Path(self._td.name)
        (self.data / "access").mkdir(parents=True, exist_ok=True)
        (self.data / "runtime").mkdir(parents=True, exist_ok=True)
        (self.data / "api-key").write_text("gateway-secret-key", encoding="utf-8")
        conn_init = {
            "workspace_id": "ws-1",
            "assistant_id": "asst-1",
            "instance_id": "inst-1",
            "port": 18765,
            "base_url": "http://127.0.0.1:18765",
            "data_url": "http://127.0.0.1:18766",
        }
        (self.data / "connection.json").write_text(json.dumps(conn_init), encoding="utf-8")
        # Start minimal SuperAgentGateway conversation endpoint backed by real handle_conversation.
        self.gw = SuperAgentGateway(
            self.data,
            conn_init,
            python_executable=Path(sys.executable),
            base_env={},
            manage_dsh=False,
        )
        self.gw_app = web.Application()
        self.gw_app.router.add_route("*", "/momo/v1/conversation{tail:.*}", self.gw.handle_conversation)
        self.gw_runner = web.AppRunner(self.gw_app)
        await self.gw_runner.setup()
        self.gw_site = web.TCPSite(self.gw_runner, "127.0.0.1", 0)
        await self.gw_site.start()
        self.gw_port = self.gw_site._server.sockets[0].getsockname()[1]

        # Wire AccessService pointing at our live gateway port.
        conn = json.loads((self.data / "connection.json").read_text())
        conn["base_url"] = f"http://127.0.0.1:{self.gw_port}"
        (self.data / "connection.json").write_text(json.dumps(conn), encoding="utf-8")
        self.access = AccessService(self.data)
        self.access.tunnel.enabled = True
        self.access.session = ClientSession()
        self.device_token = "device-bearer-token"
        self.access.store.authorized = lambda tok: tok == self.device_token
        self.access.store.device_id = lambda tok: "iphone-1" if tok == self.device_token else None

        self.acc_app = web.Application()
        self.acc_app.router.add_route("*", "/{tail:.*}", self.access.public)
        self.acc_runner = web.AppRunner(self.acc_app)
        await self.acc_runner.setup()
        self.acc_site = web.TCPSite(self.acc_runner, "127.0.0.1", 0)
        await self.acc_site.start()
        self.acc_port = self.acc_site._server.sockets[0].getsockname()[1]

    async def asyncTearDown(self):
        await self.access.session.close()
        await self.acc_runner.cleanup()
        await self.gw_runner.cleanup()
        for db in (getattr(self.gw.store, "db", None), getattr(self.gw.bridge, "db", None), getattr(self.access.store, "db", None)):
            if db is not None:
                db.close()
        self._td.cleanup()

    async def test_gateway_and_access_proxy_stream_mp4_head_range_206_and_416(self):
        mp4_bytes = _make_minimal_mp4(brand=b"mp42", duration=8000)
        digest = hashlib.sha256(mp4_bytes).hexdigest()
        self.gw.attachment_assets.mkdir(parents=True, exist_ok=True)
        (self.gw.attachment_assets / digest).write_bytes(mp4_bytes)

        async with ClientSession() as client:
            for label, base, token in [
                ("gateway-direct", f"http://127.0.0.1:{self.gw_port}", "gateway-secret-key"),
                ("access-proxy", f"http://127.0.0.1:{self.acc_port}", self.device_token),
            ]:
                url = f"{base}/momo/v1/conversation/attachments/{digest}"
                auth = {"Authorization": f"Bearer {token}"}

                with self.subTest(endpoint=label, case="HEAD"):
                    async with client.head(url, headers=auth) as r:
                        self.assertEqual(r.status, 200)
                        self.assertEqual(r.headers.get("Content-Type"), "video/mp4")
                        self.assertEqual(r.headers.get("Accept-Ranges"), "bytes")
                        self.assertEqual(r.headers.get("Content-Length"), str(len(mp4_bytes)))
                        self.assertEqual(await r.read(), b"")

                with self.subTest(endpoint=label, case="GET-full"):
                    async with client.get(url, headers=auth) as r:
                        self.assertEqual(r.status, 200)
                        self.assertEqual(r.headers.get("Content-Type"), "video/mp4")
                        self.assertEqual(r.headers.get("Accept-Ranges"), "bytes")
                        self.assertIn("immutable", r.headers.get("Cache-Control", ""))
                        self.assertEqual(await r.read(), mp4_bytes)

                with self.subTest(endpoint=label, case="GET-range-probe-0-1"):
                    async with client.get(url, headers={**auth, "Range": "bytes=0-1"}) as r:
                        self.assertEqual(r.status, 206)
                        self.assertEqual(r.headers.get("Content-Type"), "video/mp4")
                        self.assertEqual(r.headers.get("Accept-Ranges"), "bytes")
                        self.assertEqual(r.headers.get("Content-Range"), f"bytes 0-1/{len(mp4_bytes)}")
                        self.assertEqual(r.headers.get("Content-Length"), "2")
                        self.assertEqual(await r.read(), mp4_bytes[:2])

                with self.subTest(endpoint=label, case="GET-range-middle"):
                    async with client.get(url, headers={**auth, "Range": "bytes=16-63"}) as r:
                        self.assertEqual(r.status, 206)
                        self.assertEqual(r.headers.get("Content-Range"), f"bytes 16-63/{len(mp4_bytes)}")
                        self.assertEqual(await r.read(), mp4_bytes[16:64])

                with self.subTest(endpoint=label, case="GET-range-suffix"):
                    async with client.get(url, headers={**auth, "Range": "bytes=-16"}) as r:
                        self.assertEqual(r.status, 206)
                        self.assertEqual(r.headers.get("Content-Range"), f"bytes {len(mp4_bytes) - 16}-{len(mp4_bytes) - 1}/{len(mp4_bytes)}")
                        self.assertEqual(await r.read(), mp4_bytes[-16:])

                with self.subTest(endpoint=label, case="GET-range-open-ended"):
                    async with client.get(url, headers={**auth, "Range": "bytes=32-"}) as r:
                        self.assertEqual(r.status, 206)
                        self.assertEqual(r.headers.get("Content-Range"), f"bytes 32-{len(mp4_bytes) - 1}/{len(mp4_bytes)}")
                        self.assertEqual(await r.read(), mp4_bytes[32:])

                with self.subTest(endpoint=label, case="GET-range-malformed-and-inverted"):
                    async with client.get(url, headers={**auth, "Range": "bytes=abc-def"}) as r:
                        self.assertIn(r.status, (200, 416))
                    async with client.get(url, headers={**auth, "Range": "bytes=64-16"}) as r:
                        self.assertEqual(r.status, 416)
                        self.assertEqual(r.headers.get("Content-Range"), f"bytes */{len(mp4_bytes)}")

                with self.subTest(endpoint=label, case="GET-range-invalid-416"):
                    async with client.get(url, headers={**auth, "Range": f"bytes={len(mp4_bytes) + 100}-"}) as r:
                        self.assertEqual(r.status, 416)
                        self.assertEqual(r.headers.get("Content-Range"), f"bytes */{len(mp4_bytes)}")
                        self.assertEqual(r.headers.get("Accept-Ranges"), "bytes")

                with self.subTest(endpoint=label, case="HEAD-then-GET-keepalive-reuse"):
                    # Verify HTTP/1.1 persistent connection remains clean after HEAD + Content-Length.
                    async with client.head(url, headers=auth) as r1:
                        self.assertEqual(r1.status, 200)
                        self.assertEqual(await r1.read(), b"")
                    async with client.get(url, headers={**auth, "Range": "bytes=0-7"}) as r2:
                        self.assertEqual(r2.status, 206)
                        self.assertEqual(await r2.read(), mp4_bytes[:8])

        # Verify 0-byte empty file does not crash sniffing or Range handling.
        empty_digest = hashlib.sha256(b"").hexdigest()
        (self.gw.attachment_assets / empty_digest).write_bytes(b"")
        async with ClientSession() as client:
            for label, base, token in [
                ("gateway-direct", f"http://127.0.0.1:{self.gw_port}", "gateway-secret-key"),
                ("access-proxy", f"http://127.0.0.1:{self.acc_port}", self.device_token),
            ]:
                url = f"{base}/momo/v1/conversation/attachments/{empty_digest}"
                auth = {"Authorization": f"Bearer {token}"}
                with self.subTest(endpoint=label, case="empty-file"):
                    async with client.get(url, headers=auth) as r:
                        self.assertEqual(r.status, 200)
                        self.assertEqual(r.headers.get("Content-Type"), "application/octet-stream")
                        self.assertEqual(await r.read(), b"")
                    async with client.get(url, headers={**auth, "Range": "bytes=0-1"}) as r:
                        self.assertEqual(r.status, 416)


if __name__ == "__main__":
    unittest.main()

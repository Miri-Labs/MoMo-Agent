"""Run a built iOS simulator test through real Mac access, context HTTP and SQLite.

uv run --with aiohttp --with aiortc python Tests/Support/run-audio-receipt-e2e.py \
    --xctestrun PATH --simulator UDID --case intact
Use --case corrupt for repair, or --case legacy --backend-tree PATH for an old checkout.
"""
import argparse
import asyncio
import hashlib
import json
from pathlib import Path
import plistlib
import secrets
import sqlite3
import sys
import tempfile
import uuid

from aiohttp import ClientSession, web


async def run(args):
    backend = args.backend_tree / "Apps/MacApp"
    sys.path[:0] = [str(backend / "Access"), str(backend / "Context")]
    from access_server import AccessService, public_application
    from context_server import ContextService

    with tempfile.TemporaryDirectory(prefix="momo-receipt-") as temp:
        root = Path(temp)
        (root / "api-key").write_text(secrets.token_urlsafe(32))
        connection = {name: str(uuid.uuid4()) for name in ("assistant_id", "workspace_id", "instance_id")}
        connection.update(port=1, data_url="http://127.0.0.1:0", base_url="http://127.0.0.1:1")
        context = ContextService(root, connection)
        connection["data_url"] = f"http://127.0.0.1:{context.server.server_port}"
        (root / "connection.json").write_text(json.dumps(connection))
        # Receipt tests keep the production HTTP handler and store, with the speech worker stopped.
        context.threads[0].start()
        access = AccessService(root)
        access.tunnel.enabled = True
        payload_requests = 0
        uploads = []
        checks = []
        clips = []
        key = secrets.token_urlsafe(48)

        @web.middleware
        async def lose_first_reply(request, handler):
            nonlocal payload_requests
            is_upload = request.method == "POST" and request.path == "/context/v1/audio/chunks"
            if args.case == "intact" and request.path.endswith("/audio/stream"):
                raise web.HTTPServiceUnavailable(reason="Full original is deliberately unavailable")
            if is_upload:
                payload_requests += 1
            response = await handler(request)
            if request.path.endswith("/audio/clip") and response.status == 200:
                clips.append((int(request.query["start_us"]), len(response.body)))
            if request.path.endswith("/batch-status") and response.status == 200:
                if (await request.json()).get("verify_files"):
                    checks.append(json.loads(response.body))
            if is_upload and response.status == 200:
                uploads.append(json.loads(response.body))
                if len(uploads) == 1:
                    if args.case == "corrupt":
                        path, _ = stored_chunk()
                        with path.open("r+b") as audio:
                            first = audio.read(1)
                            audio.seek(0)
                            audio.write(bytes([first[0] ^ 255]))
                    request.transport.abort()
            return response

        def stored_chunk():
            with sqlite3.connect(context.directory / "context.sqlite") as db:
                [(name, sha)] = db.execute("SELECT relative_path, sha256 FROM audio_chunks")
            return context.directory / name, sha

        app = public_application(access)
        app.middlewares.insert(0, lose_first_reply)
        runner = web.AppRunner(app, access_log=None)
        try:
            async with ClientSession() as access.session:
                await runner.setup()
                site = web.TCPSite(runner, "127.0.0.1", 0)
                await site.start()
                url = f"http://127.0.0.1:{runner.addresses[0][1]}"
                invitation = access.store.invite(url)
                device = access.store.request(invitation["id"], "Receipt integration test", key)
                access.store.decide(device["id"], True)
                config = plistlib.loads(args.xctestrun.read_bytes())
                config["MoMoAgentIntegrationTests"].setdefault("EnvironmentVariables", {}).update(
                    MOMO_RECEIPT_E2E_URL=url + "/context", MOMO_RECEIPT_E2E_KEY=key,
                    MOMO_PLAYBACK_E2E="1" if args.case == "intact" else "0")
                # Xcode resolves __TESTROOT__ relative to the run file.
                with tempfile.NamedTemporaryFile(dir=args.xctestrun.parent, suffix=".xctestrun") as runfile:
                    plistlib.dump(config, runfile)
                    runfile.flush()
                    proc = await asyncio.create_subprocess_exec(
                        "xcodebuild", "test-without-building", "-xctestrun", runfile.name,
                        "-destination", f"id={args.simulator}", "-parallel-testing-enabled", "NO",
                        "-only-testing:MoMoAgentIntegrationTests/MacAudioTransferRobustnessTests/testLostReceiptOverRealMacConnection")
                    if await proc.wait() != 0:
                        raise RuntimeError("iOS receipt test failed")
                expected = 1 if args.case == "intact" else 2
                assert payload_requests == len(uploads) == expected, (args.case, payload_requests, len(uploads))
                assert len(checks) == 1, (args.case, len(checks))
                verified = checks[0]["statuses"][uploads[0]["chunk_id"]].get("verified_source_id")
                assert verified == (uploads[0]["source_id"] if args.case == "intact" else None)
                path, sha = stored_chunk()
                assert hashlib.sha256(path.read_bytes()).hexdigest() == sha == uploads[0]["sha256"]
                if args.case == "intact":
                    assert {0, 3_000_000, 13_000_000} <= {start for start, _ in clips}, clips
                    assert all(size < path.stat().st_size for _, size in clips), clips
                print(f"PASS {args.case}: {expected} payload(s), one verification, one intact stored chunk")
        finally:
            await runner.cleanup()
            context.close()
            access.store.db.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xctestrun", required=True, type=Path)
    parser.add_argument("--simulator", required=True)
    parser.add_argument("--backend-tree", type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument("--case", choices=["intact", "corrupt", "legacy"], required=True)
    asyncio.run(run(parser.parse_args()))

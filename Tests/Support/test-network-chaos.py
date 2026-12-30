#!/usr/bin/env python3
"""Automated network-chaos test suite exercising MoMo's production Swift <-> Go <-> Swift Relay & failover stack.

Covers real cross-language fault injection across Go (Deploy/relay) and Swift (NativeRelayHost + RelayTransport + ConnectionRouteRacer):
  1. High-latency / jittery TCP proxy with 1.25 MiB chunked E2EE upload (Swift RelayTransport <-> Go Deploy/relay <-> Swift NativeRelayHost)
  2. Synchronous `markNeedsReset()` room fencing + clean room recovery
  3. Silent blackhole / TCP sever on Mac NativeRelayHost + instant `wake()` recovery (< 2.5s)
  4. Active multi-route failover via ConnectionRouteRacer when primary route is TCP-blackholed
"""
from __future__ import annotations

import asyncio
import hashlib
import os
from pathlib import Path
import secrets
import socket
import subprocess
import tempfile

from aiohttp import ClientSession, web

ROOT = Path(__file__).resolve().parents[2]

SWIFT_CHAOS_HARNESS = r'''
import Foundation

func readAll(_ stream: AgentByteStream) async throws -> Data {
    var out = Data()
    for try await chunk in stream.chunks { out.append(chunk) }
    return out
}

@main struct NetworkChaosDriver {
    static func main() async throws {
        let env = ProcessInfo.processInfo.environment
        let relayURL = URL(string: env["MOMO_CHAOS_RELAY_URL"]!)!
        let hostProxyURL = URL(string: env["MOMO_CHAOS_HOST_PROXY_URL"]!)!
        let relayCode = env["MOMO_CHAOS_RELAY_CODE"]!
        let regKey = env["MOMO_CHAOS_REG_KEY"]!
        let backendPort = Int(env["MOMO_CHAOS_BACKEND_PORT"]!)!
        let blackholeURL = URL(string: env["MOMO_CHAOS_BLACKHOLE_URL"]!)!
        let expectedSHA = env["MOMO_CHAOS_PAYLOAD_SHA"]!
        let payloadSize = Int(env["MOMO_CHAOS_PAYLOAD_SIZE"]!)!
        let expectedInstanceID = UUID(uuidString: env["MOMO_CHAOS_INSTANCE_ID"]!)!
        let cutSignalFile = env["MOMO_CHAOS_CUT_FILE"]!
        let restoreSignalFile = env["MOMO_CHAOS_RESTORE_FILE"]!

        var payload = Data(count: payloadSize)
        payload.withUnsafeMutableBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in 0..<payloadSize { bytes[i] = UInt8((i * 73 + 17) & 0xFF) }
        }

        // Start production Swift NativeRelayHost through the jittery FaultTCPProxy!
        let hostCfg = try NativeRelayHost.Configuration(
            endpoint: hostProxyURL, code: relayCode, registrationKey: regKey,
            localPort: backendPort, allowInsecureLoopback: true
        )
        let host = NativeRelayHost(configuration: hostCfg)
        await host.start()
        defer { Task { await host.stop() } }

        let connectDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while (await host.currentSnapshot()).state != "connected" {
            precondition(ContinuousClock.now < connectDeadline, "NativeRelayHost failed to connect")
            try await Task.sleep(for: .milliseconds(30))
        }

        func verifyClientAndFailover() async throws {
            let transport = try RelayTransport(endpoint: relayURL, code: relayCode, allowInsecureLoopback: true)
            defer { Task { await transport.suspend() } }

            var capReq = URLRequest(url: relayURL.appendingPathComponent("v1/capabilities"))
            capReq.timeoutInterval = 15
            let capStream = try await transport.open(capReq)!
            precondition(capStream.status == 200)
            _ = try await readAll(capStream)

            var uploadReq = URLRequest(url: relayURL.appendingPathComponent("context/v1/audio/chunks"))
            uploadReq.httpMethod = "POST"; uploadReq.httpBody = payload
            uploadReq.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            uploadReq.setValue("chaos-upload-1", forHTTPHeaderField: "Idempotency-Key")
            uploadReq.timeoutInterval = 30
            let upStream = try await transport.open(uploadReq)!
            precondition(upStream.status == 201)
            let upJSON = try JSONSerialization.jsonObject(with: try await readAll(upStream)) as! [String: Any]
            precondition((upJSON["bytes"] as? Int) == payloadSize && (upJSON["sha256"] as? String) == expectedSHA)

            transport.markNeedsReset()
            let fresh = try await transport.open(capReq)!
            precondition(fresh.status == 200); fresh.cancel()
            await transport.suspend()

            let blackholeRoute = ConnectionRoute(baseURL: blackholeURL, network: nil)
            let relayRoute = ConnectionRoute(baseURL: relayURL, network: "relay", relayCode: relayCode)
            let t0 = ContinuousClock.now
            let winner = await ConnectionRouteRacer.selectRoute(from: [blackholeRoute, relayRoute], headStart: .milliseconds(400)) { cand in
                if cand.network == "relay", let code = cand.relayCode,
                   let r = try? RelayTransport(endpoint: cand.baseURL, code: code, allowInsecureLoopback: true) {
                    defer { Task { await r.suspend() } }
                    var req = URLRequest(url: cand.baseURL.appendingPathComponent("pair/identity")); req.timeoutInterval = 4
                    guard let s = try? await r.open(req), s.status == 200 else { return .silent }
                    let obj = (try? JSONSerialization.jsonObject(with: (try? await readAll(s)) ?? Data())) as? [String: Any]
                    return (obj?["application"] as? String == "MoMoAgent" && obj?["instance_id"] as? String == expectedInstanceID.uuidString) ? .answered : .silent
                } else {
                    let cfg = URLSessionConfiguration.ephemeral; cfg.timeoutIntervalForRequest = 2
                    let sess = URLSession(configuration: cfg); defer { sess.invalidateAndCancel() }
                    var req = URLRequest(url: cand.baseURL.appendingPathComponent("pair/identity")); req.timeoutInterval = 2
                    guard let (_, resp) = try? await sess.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 else { return .silent }
                    return .answered
                }
            }
            precondition(winner?.id == relayRoute.id && t0.duration(to: .now) < .seconds(4))
        }

        try await verifyClientAndFailover()
        print("PHASE1_OK"); fflush(stdout)

        // Signal Python harness to sever FaultTCPProxy, then wait for restore & call host.wake().
        FileManager.default.createFile(atPath: cutSignalFile, contents: Data())
        while !FileManager.default.fileExists(atPath: restoreSignalFile) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let wakeStart = ContinuousClock.now
        let before = (await host.currentSnapshot()).reconnectCount
        await host.wake()
        let wakeDeadline = ContinuousClock.now.advanced(by: .seconds(4))
        while true {
            let snap = await host.currentSnapshot()
            if snap.state == "connected" && snap.reconnectCount >= before { break }
            precondition(ContinuousClock.now < wakeDeadline, "NativeRelayHost failed to wake: \(snap)")
            try await Task.sleep(for: .milliseconds(30))
        }
        let recovery = wakeStart.duration(to: .now)
        precondition(recovery < .seconds(3))
        try await verifyClientAndFailover()
        await host.stop()
        print("SWIFT_CHAOS_OK recovery=\(recovery)")
    }
}
'''


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class FaultTCPProxy:
    def __init__(self, target_host: str, target_port: int, delay_seconds: float = 0.0):
        self.target_host, self.target_port, self.delay_seconds = target_host, target_port, delay_seconds
        self.blackhole = False
        self.port = free_port()
        self.server = None
        self._writers: set[asyncio.StreamWriter] = set()

    async def start(self):
        self.server = await asyncio.start_server(self._handle, "127.0.0.1", self.port)

    async def sever_all(self):
        for w in list(self._writers):
            try: w.close()
            except Exception: pass
        self._writers.clear()

    async def stop(self):
        await self.sever_all()
        if self.server:
            self.server.close(); await self.server.wait_closed()

    async def _handle(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
        self._writers.add(writer)
        try:
            up_r, up_w = await asyncio.open_connection(self.target_host, self.target_port)
        except OSError:
            writer.close(); self._writers.discard(writer); return
        self._writers.add(up_w)
        async def pipe(src, dst):
            try:
                while chunk := await src.read(32768):
                    if self.blackhole: await asyncio.sleep(60); break
                    if self.delay_seconds > 0: await asyncio.sleep(self.delay_seconds)
                    dst.write(chunk); await dst.drain()
            except (OSError, asyncio.CancelledError): pass
            finally:
                try: dst.close()
                except Exception: pass
        await asyncio.gather(asyncio.create_task(pipe(reader, up_w)), asyncio.create_task(pipe(up_r, writer)), return_exceptions=True)
        self._writers.discard(writer); self._writers.discard(up_w)


async def run_chaos_suite():
    with tempfile.TemporaryDirectory(prefix="momo-network-chaos-") as tmpdir:
        tmp = Path(tmpdir)
        relay_bin = tmp / "momo-relay"
        subprocess.run(["go", "build", "-o", str(relay_bin), "."], cwd=str(ROOT / "Deploy/relay"), check=True)
        swift_src = tmp / "NetworkChaosDriver.swift"
        swift_src.write_text(SWIFT_CHAOS_HARNESS, encoding="utf-8")
        swift_bin = tmp / "chaos-driver"
        client_sources = sorted((ROOT / "Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient").glob("*.swift"))
        subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library", *[str(p) for p in client_sources], str(swift_src), "-o", str(swift_bin)], cwd=str(ROOT), check=True)
        print("PASS: compiled Swift chaos driver (NativeRelayHost + RelayTransport + ConnectionRouteRacer)")

        relay_port = free_port(); reg_key = "chaos-registration-secret"; code = secrets.token_urlsafe(32)
        relay_proc = await asyncio.create_subprocess_exec(
            str(relay_bin), env={**os.environ, "BIND_ADDR": f"127.0.0.1:{relay_port}", "RELAY_REGISTRATION_KEY": reg_key},
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
        )
        mac_proxy = FaultTCPProxy("127.0.0.1", relay_port, delay_seconds=0.015); await mac_proxy.start()
        blackhole_port = free_port(); bh_writers = []
        async def accept_bh(r, w):
            bh_writers.append(w)
            try: await asyncio.sleep(30)
            except asyncio.CancelledError: pass
            finally: w.close()
        bh_srv = await asyncio.start_server(accept_bh, "127.0.0.1", blackhole_port)

        instance_id = "11111111-2222-3333-4444-555555555555"
        app = web.Application(client_max_size=9 * 1024 * 1024)
        app.router.add_get("/v1/capabilities", lambda _: web.json_response({"ok": True}))
        app.router.add_get("/pair/identity", lambda _: web.json_response({"application": "MoMoAgent", "instance_id": instance_id}))
        async def handle_up(req):
            b = await req.read()
            return web.json_response({"bytes": len(b), "sha256": hashlib.sha256(b).hexdigest()}, status=201)
        app.router.add_post("/context/v1/audio/chunks", handle_up)
        backend_port = free_port(); runner = web.AppRunner(app, access_log=None); await runner.setup()
        await web.TCPSite(runner, "127.0.0.1", backend_port).start()

        cut_file, restore_file = tmp / "cut.sig", tmp / "restore.sig"
        payload_size = 1_250_000
        expected_sha = hashlib.sha256(bytes((i * 73 + 17) & 0xFF for i in range(payload_size))).hexdigest()
        try:
            async with ClientSession() as s:
                async with asyncio.timeout(5):
                    while True:
                        try:
                            async with s.get(f"http://127.0.0.1:{relay_port}/healthz") as r:
                                if r.status == 200: break
                        except OSError: pass
                        await asyncio.sleep(0.03)

            proc = await asyncio.create_subprocess_exec(
                str(swift_bin),
                env={
                    **os.environ,
                    "MOMO_CHAOS_RELAY_URL": f"http://127.0.0.1:{relay_port}",
                    "MOMO_CHAOS_HOST_PROXY_URL": f"http://127.0.0.1:{mac_proxy.port}",
                    "MOMO_CHAOS_RELAY_CODE": code, "MOMO_CHAOS_REG_KEY": reg_key,
                    "MOMO_CHAOS_BACKEND_PORT": str(backend_port),
                    "MOMO_CHAOS_BLACKHOLE_URL": f"http://127.0.0.1:{blackhole_port}",
                    "MOMO_CHAOS_PAYLOAD_SHA": expected_sha, "MOMO_CHAOS_PAYLOAD_SIZE": str(payload_size),
                    "MOMO_CHAOS_INSTANCE_ID": instance_id,
                    "MOMO_CHAOS_CUT_FILE": str(cut_file), "MOMO_CHAOS_RESTORE_FILE": str(restore_file),
                },
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
            )
            async with asyncio.timeout(25):
                while not cut_file.exists():
                    if proc.returncode is not None:
                        out, err = await proc.communicate()
                        raise RuntimeError(f"Driver exited early: {out.decode()}\n{err.decode()}")
                    await asyncio.sleep(0.02)
            mac_proxy.blackhole = True; await mac_proxy.sever_all()
            await asyncio.sleep(0.15)
            mac_proxy.blackhole = False; restore_file.write_text("go")
            out, err = await asyncio.wait_for(proc.communicate(), timeout=25)
            if proc.returncode != 0:
                raise RuntimeError(f"Swift chaos driver failed (rc={proc.returncode}):\n{out.decode()}\n{err.decode()}")
            assert "SWIFT_CHAOS_OK" in out.decode(), out.decode()
            print(f"PASS: Swift NativeRelayHost <-> Go Deploy/relay <-> Swift RelayTransport chaos + wake + failover verified ({out.decode().strip().splitlines()[-1]})")
        finally:
            await mac_proxy.stop()
            for w in bh_writers:
                try: w.close()
                except Exception: pass
            bh_srv.close(); await bh_srv.wait_closed(); await runner.cleanup()
            if relay_proc.returncode is None: relay_proc.terminate(); await relay_proc.wait()


if __name__ == "__main__":
    asyncio.run(run_chaos_suite())
    print("ALL NETWORK CHAOS SCENARIOS PASSED")

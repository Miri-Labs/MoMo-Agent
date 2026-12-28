#!/usr/bin/env python3
"""Real cross-language full-stack E2E suite for MoMo Agent mobile chat delivery.

Spins up EVERY real production layer over real loopback TCP/WebSocket/HTTP/SSE sockets (zero mocked HTTP):
  Swift Client (RemoteTaskStore + AgentClient + TransportPriorityGate + RelayTransport + CoalescedJSONWriter)
    <-> FaultTCPProxy (client-side)
    <-> Go Deploy/relay (real compiled binary)
    <-> FaultTCPProxy (mac-side)
    <-> Swift NativeRelayHost (E2EE X25519 + ChaCha20-Poly1305)
    <-> Python AccessService (real PairingStore + auth + streaming proxy + header passthrough)
    <-> Python SuperAgentGateway (real ProductStore + ConversationEventHub + BridgeStore + PushOutbox)

Scenarios verified:
  1. Foreground chat delivery + live SSE + unread badge + read receipt persistence in Mac SQLite
  2. TransportPriorityGate foreground shielding under 8 concurrent /context/v1/health background requests
  3. Mid-conversation Mac TCP sever + offline Mac assistant commit + wake() + after_seq delta catch-up
  4. Offline outbox sidecar crash-recovery + cold RemoteTaskStore reload + idempotent deduplication
  5. Resumable multi-chunk binary attachment upload (420 KiB) + byte-exact SHA-256 download round-trip
  6. Message feedback (thumbs_up) + choice card response + X-MoMo-Language persistence on Mac
  7. Revoked device token -> .authenticationRequired transition with zero retry storm
"""
from __future__ import annotations

import asyncio
from contextlib import suppress
import hashlib
import json
import os
from pathlib import Path
import secrets
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time

from aiohttp import ClientSession, ClientTimeout, web

ROOT = Path(__file__).resolve().parents[2]
for _p in (ROOT / "Apps/MacApp/Runtime", ROOT / "Apps/MacApp/Context", ROOT / "Apps/MacApp/Access"):
    if str(_p) not in sys.path:
        sys.path.insert(0, str(_p))

import momo_agent
from access_server import AccessService, public_application
from superagent_gateway import SuperAgentGateway

SWIFT_E2E_DRIVER = r'''
import CryptoKit
import Foundation

struct ControlStats: Decodable {
    let contextHealthHits: Int
    let snapshotDeltaHits: Int
    let authRejectedCount: Int
    enum CodingKeys: String, CodingKey {
        case contextHealthHits = "context_health_hits"
        case snapshotDeltaHits = "snapshot_delta_hits"
        case authRejectedCount = "auth_rejected_count"
    }
}

func waitUntil(_ label: String, timeout: Duration = .seconds(10), interval: Duration = .milliseconds(25), _ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while true {
        if await condition() { return }
        if ContinuousClock.now >= deadline {
            throw NSError(domain: "FullstackE2E", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for: \(label)"])
        }
        try await Task.sleep(for: interval)
    }
}

func ctlPost(_ base: URL, _ path: String, body: [String: Any] = [:]) async throws -> [String: Any] {
    var req = URLRequest(url: base.appendingPathComponent(path))
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = try JSONSerialization.data(withJSONObject: body)
    let (data, resp) = try await URLSession.shared.data(for: req)
    guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
        throw NSError(domain: "FullstackE2E", code: 2, userInfo: [NSLocalizedDescriptionKey: "ctlPost \(path) failed: \(String(data: data, encoding: .utf8) ?? "")"])
    }
    return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
}

func ctlStats(_ base: URL) async throws -> ControlStats {
    let (data, resp) = try await URLSession.shared.data(from: base.appendingPathComponent("ctl/stats"))
    guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
        throw NSError(domain: "FullstackE2E", code: 3, userInfo: [NSLocalizedDescriptionKey: "ctlStats failed"])
    }
    return try JSONDecoder().decode(ControlStats.self, from: data)
}

func drainStream(_ stream: AgentByteStream) async throws -> Data {
    var out = Data()
    for try await chunk in stream.chunks { out.append(chunk) }
    return out
}

@main struct FullstackDeliveryE2EDriver {
    @MainActor
    static func main() async throws {
        let env = ProcessInfo.processInfo.environment
        let ctlURL = URL(string: env["MOMO_E2E_CTL_URL"]!)!
        let hostProxyURL = URL(string: env["MOMO_E2E_HOST_PROXY_URL"]!)!
        let clientProxyURL = URL(string: env["MOMO_E2E_CLIENT_PROXY_URL"]!)!
        let relayCode = env["MOMO_E2E_RELAY_CODE"]!
        let regKey = env["MOMO_E2E_REG_KEY"]!
        let accessPort = Int(env["MOMO_E2E_ACCESS_PORT"]!)!
        let deviceToken = env["MOMO_E2E_DEVICE_TOKEN"]!
        let workspaceID = UUID(uuidString: env["MOMO_E2E_WORKSPACE_ID"]!)!
        let assistantID = UUID(uuidString: env["MOMO_E2E_ASSISTANT_ID"]!)!
        let instanceID = UUID(uuidString: env["MOMO_E2E_INSTANCE_ID"]!)!
        let workDir = URL(fileURLWithPath: env["MOMO_E2E_CLIENT_DIR"]!, isDirectory: true)

        // Start production Swift NativeRelayHost connected to Go Deploy/relay via mac_proxy.
        let hostCfg = try NativeRelayHost.Configuration(
            endpoint: hostProxyURL, code: relayCode, registrationKey: regKey,
            localPort: accessPort, allowInsecureLoopback: true
        )
        let host = NativeRelayHost(configuration: hostCfg)
        await host.start()
        defer { Task { await host.stop() } }

        let connectDeadline = ContinuousClock.now.advanced(by: .seconds(6))
        while (await host.currentSnapshot()).state != "connected" {
            precondition(ContinuousClock.now < connectDeadline, "NativeRelayHost failed to connect")
            try await Task.sleep(for: .milliseconds(25))
        }

        let priorityGate = TransportPriorityGate(maxHold: .seconds(5))
        let relayTransport = try RelayTransport(
            endpoint: clientProxyURL, code: relayCode, allowInsecureLoopback: true, priorityGate: priorityGate
        )
        defer { Task { await relayTransport.suspend() } }

        let conn = AgentConnection(
            workspaceID: workspaceID, assistantID: assistantID, instanceID: instanceID,
            baseURL: clientProxyURL, dataURL: clientProxyURL.appendingPathComponent("context"),
            network: "relay", relayCode: relayCode
        )
        let client = try AgentClient(baseURL: clientProxyURL, credential: deviceToken, assistantID: assistantID, transport: relayTransport)

        let journalURL = workDir.appendingPathComponent("journal.json")
        let store = try RemoteTaskStore(file: journalURL, connection: conn, client: client)
        store.foreground()

        // ── Scenario 1: Foreground delivery + live SSE + unread + read receipt ──────────
        try await waitUntil("initial foreground sync") { store.initialMessagesSynced && store.connectionState == .ready }
        store.setDraft("你好 MoMo，帮我确认一下今晚安排")
        let task1ID = try store.enqueue()
        await store.refresh(userInitiated: true)
        try await waitUntil("scenario 1 assistant reply via SSE") {
            store.messages.contains { $0.role == "assistant" && $0.content.contains("今晚安排已确认") }
        }
        guard let firstAssistant = store.messages.first(where: { $0.role == "assistant" && $0.content.contains("今晚安排已确认") }) else {
            fatalError("Missing first assistant message")
        }
        precondition(store.tasks.contains { $0.id == task1ID }, "Missing task1")
        precondition(store.unreadMessageCount >= 1, "Expected unreadMessageCount >= 1, got \(store.unreadMessageCount)")
        let readOK = await store.markVisibleMessagesRead(through: firstAssistant.seq)
        precondition(readOK, "markVisibleMessagesRead failed")
        precondition(store.unreadMessageCount == 0, "Expected unreadMessageCount == 0 after read, got \(store.unreadMessageCount)")
        _ = try await ctlPost(ctlURL, "ctl/assert_read", body: ["through_seq": firstAssistant.seq])
        print("SCENARIO_1_OK seq=\(firstAssistant.seq)"); fflush(stdout)

        // ── Scenario 2: TransportPriorityGate foreground shielding ──────────────────────
        await priorityGate.setForegroundChatSyncActive(true)
        var bgTasks: [Task<Int, Error>] = []
        for i in 0..<8 {
            bgTasks.append(Task {
                var req = URLRequest(url: clientProxyURL.appendingPathComponent("context/v1/health"))
                req.setValue("Bearer \(deviceToken)", forHTTPHeaderField: "Authorization")
                req.setValue("e2e-bg-\(i)", forHTTPHeaderField: "X-MoMo-Device-Kind")
                req.timeoutInterval = 15
                guard let stream = try await relayTransport.open(req) else {
                    throw NSError(domain: "FullstackE2E", code: 20)
                }
                _ = try await drainStream(stream)
                return stream.status
            })
        }
        try await Task.sleep(for: .milliseconds(250))
        let statsWhileGated = try await ctlStats(ctlURL)
        precondition(statsWhileGated.contextHealthHits == 0, "Background requests leaked past priority gate: \(statsWhileGated.contextHealthHits)")

        let fgStart = ContinuousClock.now
        store.setDraft("优先通道验证消息")
        _ = try store.enqueue()
        await store.refresh(userInitiated: true)
        try await waitUntil("scenario 2 foreground reply under bg pressure", timeout: .seconds(5)) {
            store.messages.contains { $0.role == "assistant" && $0.content.contains("优先通道回执") }
        }
        let fgElapsed = fgStart.duration(to: .now)
        precondition(fgElapsed < .seconds(3.5), "Foreground chat took too long under bg load: \(fgElapsed)")
        let statsBeforeRelease = try await ctlStats(ctlURL)
        precondition(statsBeforeRelease.contextHealthHits == 0, "Background requests ran before foreground gate released: \(statsBeforeRelease.contextHealthHits)")

        await priorityGate.setForegroundChatSyncActive(false)
        for t in bgTasks {
            let status = try await t.value
            precondition(status == 200, "Expected 200 for background /context/v1/health, got \(status)")
        }
        let statsAfterRelease = try await ctlStats(ctlURL)
        precondition(statsAfterRelease.contextHealthHits == 8, "Expected 8 background hits after release, got \(statsAfterRelease.contextHealthHits)")
        print("SCENARIO_2_OK fg=\(fgElapsed) bg_hits=\(statsAfterRelease.contextHealthHits)"); fflush(stdout)

        // ── Scenario 3: Mid-conversation TCP sever + wake + SSE resume + after_seq delta catch-up ──
        let beforeDeltaHits = (try await ctlStats(ctlURL)).snapshotDeltaHits
        _ = try await ctlPost(ctlURL, "ctl/cut_mac")
        _ = try await ctlPost(ctlURL, "ctl/emit_offline_assistant", body: ["key": "offline-sse-1", "text": "断网期间 Mac 写入的补发消息"])
        try await Task.sleep(for: .milliseconds(250))
        _ = try await ctlPost(ctlURL, "ctl/restore_mac")
        await host.wake()
        let wakeDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while (await host.currentSnapshot()).state != "connected" {
            precondition(ContinuousClock.now < wakeDeadline, "NativeRelayHost failed to recover after wake")
            try await Task.sleep(for: .milliseconds(25))
        }
        await relayTransport.handleNetworkPathChange(shouldReset: true)
        await store.retryConnection()
        try await waitUntil("scenario 3 SSE cursor catch-up", timeout: .seconds(8)) {
            store.messages.contains { $0.role == "assistant" && $0.content.contains("断网期间 Mac 写入的补发消息") }
        }
        // Also exercise background delta snapshot catch-up (GET /momo/v1/conversation/snapshot?after_seq=...).
        store.background()
        _ = try await ctlPost(ctlURL, "ctl/emit_offline_assistant", body: ["key": "offline-delta-2", "text": "后台增量快照补发消息"])
        let deltaChanged = try await store.refreshInboxInBackground()
        precondition(deltaChanged, "Expected refreshInboxInBackground to apply delta snapshot")
        precondition(store.messages.contains { $0.role == "assistant" && $0.content.contains("后台增量快照补发消息") }, "Missing delta snapshot message")
        let msgIDs = store.messages.map(\.id)
        precondition(Set(msgIDs).count == msgIDs.count, "Duplicate messages found after delta catch-up")
        let afterDeltaHits = (try await ctlStats(ctlURL)).snapshotDeltaHits
        precondition(afterDeltaHits > beforeDeltaHits, "Expected after_seq delta snapshot query, before=\(beforeDeltaHits) after=\(afterDeltaHits)")
        print("SCENARIO_3_OK delta_hits=\(afterDeltaHits - beforeDeltaHits) total_msgs=\(msgIDs.count)"); fflush(stdout)

        // ── Scenario 4: Offline outbox sidecar crash-recovery + cold reload + idempotent retry ──
        // Journal checkpoint was just flushed synchronously by refreshInboxInBackground; now simulate offline enqueue + sudden kill!
        _ = try await ctlPost(ctlURL, "ctl/blackhole_client")
        store.setDraft("离线时发出的消息：电梯场景")
        let offlineTaskID = try store.enqueue()

        let outboxSidecarURL = journalURL.appendingPathExtension("outbox")
        precondition(FileManager.default.fileExists(atPath: outboxSidecarURL.path), "Expected .outbox sidecar on disk")
        let coldJournalURL = workDir.appendingPathComponent("cold-recovery.json")
        let coldOutboxURL = coldJournalURL.appendingPathExtension("outbox")
        try FileManager.default.copyItem(at: journalURL, to: coldJournalURL)
        try FileManager.default.copyItem(at: outboxSidecarURL, to: coldOutboxURL)

        let rawJournalText = try String(contentsOf: coldJournalURL, encoding: .utf8)
        let rawOutboxText = try String(contentsOf: coldOutboxURL, encoding: .utf8)
        precondition(!rawJournalText.contains(offlineTaskID.uuidString), "Main journal should NOT yet contain pre-crash task")
        precondition(rawOutboxText.contains(offlineTaskID.uuidString), "Outbox sidecar MUST contain offline task")

        store.retire()
        _ = try await ctlPost(ctlURL, "ctl/restore_client")
        await relayTransport.handleNetworkPathChange(shouldReset: true)

        let reloaded = try RemoteTaskStore(file: coldJournalURL, connection: conn, client: client)
        precondition(reloaded.tasks.contains { $0.id == offlineTaskID }, "Cold reload failed to recover offline task from .outbox sidecar")
        reloaded.foreground()
        try await waitUntil("scenario 4 offline outbox delivered and replied", timeout: .seconds(10)) {
            reloaded.messages.contains { $0.role == "user" && $0.content.contains("离线时发出的消息：电梯场景") }
                && reloaded.messages.contains { $0.role == "assistant" && $0.content.contains("电梯离线消息已收到") }
        }
        // Explicitly re-submit the exact same operationID over Relay to verify Mac SQLite idempotency.
        let dupRun = try await client.submitMessage(input: "离线时发出的消息：电梯场景", operationID: offlineTaskID)
        precondition(!dupRun.runID.isEmpty, "Duplicate idempotent submit should return existing run")
        _ = try await ctlPost(ctlURL, "ctl/assert_single_op", body: ["operation_id": offlineTaskID.uuidString.lowercased()])
        print("SCENARIO_4_OK op=\(offlineTaskID.uuidString.lowercased())"); fflush(stdout)

        // ── Scenario 5: Resumable multi-chunk binary attachment upload (420 KiB) + SHA-256 download ──
        let payloadSize = 420 * 1024
        var payload = Data(count: payloadSize)
        payload.withUnsafeMutableBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in 0..<payloadSize { bytes[i] = UInt8((i * 131 + 29) & 0xFF) }
        }
        let expectedSHA = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let receipt = try await client.uploadConversationAttachment(
            payload, mediaType: "image/png", filename: "e2e-photo.png",
            operationID: UUID(), resumable: true, probeServerOffsetFirst: true, chunkSize: 128 * 1024
        )
        precondition(receipt.assetSHA256 == expectedSHA && receipt.byteCount == payloadSize, "Unexpected upload receipt: \(receipt)")
        let downloaded = try await client.conversationAttachment(sha256: receipt.assetSHA256)
        precondition(downloaded == payload, "Downloaded attachment bytes mismatch (got \(downloaded.count) bytes)")
        _ = try await ctlPost(ctlURL, "ctl/assert_attachment", body: ["sha256": expectedSHA, "byte_count": payloadSize])
        print("SCENARIO_5_OK sha=\(expectedSHA.prefix(12)) bytes=\(payloadSize)"); fflush(stdout)

        // ── Scenario 6: Message feedback + choice card response + X-MoMo-Language ───────
        let fbOK = await reloaded.setMessageFeedback(messageID: firstAssistant.id, reaction: "thumbs_up")
        precondition(fbOK && reloaded.messageFeedback[firstAssistant.id] == "thumbs_up", "Message feedback failed")
        let choiceReq = ChatChoiceDecisionRequest(
            messageID: firstAssistant.id, cardKey: "plan-card", cardID: "plan-card",
            cardKind: "choice", cardTopic: "evening", cardTitle: "今晚安排",
            disposition: "proceed", selectedOptionIDs: ["opt_a"],
            selectedLabels: ["按原计划执行"], unselectedLabels: ["改期"],
            replyText: "按原计划执行", sendReply: true
        )
        let choiceResp = await reloaded.respondToChoice(choiceReq)
        precondition(choiceResp?.ok == true, "respondToChoice failed")
        precondition(reloaded.choiceStates["\(firstAssistant.id):plan-card"]?.disposition == "proceed", "Missing persisted choice state")
        try await waitUntil("scenario 6 choice reply assistant message", timeout: .seconds(8)) {
            reloaded.messages.contains { $0.role == "assistant" && $0.content.contains("已按原计划执行") }
        }
        let expectedLang = try client.authorizedURLRequest(path: ["v1", "capabilities"]).value(forHTTPHeaderField: "X-MoMo-Language") ?? ""
        precondition(!expectedLang.isEmpty, "Missing X-MoMo-Language header on AgentClient")
        _ = try await ctlPost(ctlURL, "ctl/assert_feedback_and_lang", body: [
            "message_id": firstAssistant.id, "reaction": "thumbs_up", "card_key": "plan-card",
            "expected_language": expectedLang,
        ])
        print("SCENARIO_6_OK msg=\(firstAssistant.id)"); fflush(stdout)

        // ── Scenario 7: Revoked device token -> .authenticationRequired, zero retry storm ──
        _ = try await ctlPost(ctlURL, "ctl/revoke_device")
        reloaded.setDraft("撤权后尝试发送的消息")
        _ = try reloaded.enqueue()
        await reloaded.refresh(userInitiated: true)
        try await waitUntil("scenario 7 authenticationRequired", timeout: .seconds(5)) {
            reloaded.connectionState == .authenticationRequired && !reloaded.canContactServer
        }
        let rejectedImmediately = (try await ctlStats(ctlURL)).authRejectedCount
        try await Task.sleep(for: .milliseconds(700))
        let rejectedAfterWait = (try await ctlStats(ctlURL)).authRejectedCount
        precondition(rejectedImmediately >= 1, "Expected at least 1 401 rejection, got \(rejectedImmediately)")
        precondition(rejectedAfterWait - rejectedImmediately <= 2, "Retry storm detected after revocation: \(rejectedImmediately) -> \(rejectedAfterWait)")
        print("SCENARIO_7_OK rejected=\(rejectedImmediately)->\(rejectedAfterWait)"); fflush(stdout)

        reloaded.retire()
        await relayTransport.suspend()
        await host.stop()
        print("FULLSTACK_E2E_ALL_7_OK")
    }
}
'''


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def find_contiguous_ports(count: int = 4) -> int:
    """Find `count` contiguous free loopback TCP ports for MoMo runtime/context/access/control."""
    for base in range(21000, 58000, count):
        sockets: list[socket.socket] = []
        try:
            for offset in range(count):
                s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                s.bind(("127.0.0.1", base + offset))
                sockets.append(s)
            return base
        except OSError:
            continue
        finally:
            for s in sockets:
                s.close()
    raise RuntimeError("Could not allocate contiguous loopback ports")


class FaultTCPProxy:
    def __init__(self, target_host: str, target_port: int):
        self.target_host, self.target_port = target_host, target_port
        self.blackhole = False
        self.port = free_port()
        self.server = None
        self._writers: set[asyncio.StreamWriter] = set()

    async def start(self) -> None:
        self.server = await asyncio.start_server(self._handle, "127.0.0.1", self.port)

    async def sever_all(self) -> None:
        for w in list(self._writers):
            with suppress(Exception):
                w.close()
        self._writers.clear()

    async def stop(self) -> None:
        await self.sever_all()
        if self.server:
            self.server.close()
            await self.server.wait_closed()

    async def _handle(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        self._writers.add(writer)
        if self.blackhole:
            try:
                await asyncio.sleep(60)
            except asyncio.CancelledError:
                pass
            finally:
                with suppress(Exception):
                    writer.close()
                self._writers.discard(writer)
            return
        try:
            up_r, up_w = await asyncio.open_connection(self.target_host, self.target_port)
        except OSError:
            writer.close()
            self._writers.discard(writer)
            return
        self._writers.add(up_w)

        async def pipe(src: asyncio.StreamReader, dst: asyncio.StreamWriter) -> None:
            try:
                while chunk := await src.read(32768):
                    if self.blackhole:
                        await asyncio.sleep(60)
                        break
                    dst.write(chunk)
                    await dst.drain()
            except (OSError, asyncio.CancelledError):
                pass
            finally:
                with suppress(Exception):
                    dst.close()

        await asyncio.gather(asyncio.create_task(pipe(reader, up_w)), asyncio.create_task(pipe(up_r, writer)), return_exceptions=True)
        self._writers.discard(writer)
        self._writers.discard(up_w)


def _reply_for_user_text(text: str) -> str:
    if "今晚安排" in text:
        return (
            "今晚安排已确认：19:30 项目同步会。\n\n"
            "```momo-choices\n"
            '{"id":"plan-card","kind":"choice","title":"今晚安排","options":[{"id":"opt_a","label":"按原计划执行"},{"id":"opt_b","label":"改期"}]}\n'
            "```"
        )
    if "优先通道验证" in text:
        return "优先通道回执：前台消息未被后台阻塞。"
    if "电梯场景" in text:
        return "电梯离线消息已收到，已同步至主对话。"
    if "按原计划执行" in text:
        return "已按原计划执行今晚安排。"
    return f"已收到：{text}"


async def run_fullstack_e2e() -> None:
    with tempfile.TemporaryDirectory(prefix="momo-fullstack-e2e-") as tmpdir:
        tmp = Path(tmpdir)
        relay_bin = tmp / "momo-relay"
        subprocess.run(["go", "build", "-o", str(relay_bin), "."], cwd=str(ROOT / "Deploy/relay"), check=True)

        swift_src = tmp / "FullstackDeliveryE2EDriver.swift"
        swift_src.write_text(SWIFT_E2E_DRIVER, encoding="utf-8")
        swift_bin = tmp / "fullstack-e2e-driver"
        client_sources = sorted((ROOT / "Packages/MoMoAgentAgentClient/Sources/MoMoAgentClient").glob("*.swift"))
        subprocess.run(
            ["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library", *[str(p) for p in client_sources], str(swift_src), "-o", str(swift_bin)],
            cwd=str(ROOT),
            check=True,
        )
        print("PASS: compiled real Go Deploy/relay + Swift full-stack driver")

        # 1. Initialize real Mac data directory with contiguous ports (runtime, context, access, control).
        base_port = find_contiguous_ports(4)
        data = tmp / "Agent"
        conn = momo_agent.initialize(data, base_port)
        # Keep unrelated background briefing LLM jobs paused during deterministic E2E.
        base_env = {**momo_agent.child_environment(data), "MOMO_BACKGROUND_HOLD": "1"}

        stats = {"context_health_hits": 0, "snapshot_delta_hits": 0, "auth_rejected_count": 0}

        # 2. Start real SuperAgentGateway on base_port (with read-only telemetry middleware).
        gateway = SuperAgentGateway(data, conn, python_executable=Path(sys.executable), base_env=base_env, manage_dsh=False)
        gw_app = gateway.create_app()

        @web.middleware
        async def gw_telemetry(request: web.Request, handler):
            if request.method == "GET" and request.path == "/momo/v1/conversation/snapshot" and request.query.get("after_seq"):
                stats["snapshot_delta_hits"] += 1
            return await handler(request)

        gw_app.middlewares.insert(0, gw_telemetry)
        gw_runner = web.AppRunner(gw_app, access_log=None)
        await gw_runner.setup()
        await web.TCPSite(gw_runner, "127.0.0.1", base_port).start()

        # 3. Start lightweight real Context upstream on base_port + 1 for /context/v1/health priority-gate test.
        ctx_app = web.Application()

        async def ctx_health(_req: web.Request) -> web.Response:
            stats["context_health_hits"] += 1
            await asyncio.sleep(0.05)
            return web.json_response({"ok": True, "hits": stats["context_health_hits"]})

        ctx_app.router.add_get("/v1/health", ctx_health)
        ctx_runner = web.AppRunner(ctx_app, access_log=None)
        await ctx_runner.setup()
        await web.TCPSite(ctx_runner, "127.0.0.1", base_port + 1).start()

        # 4. Start real AccessService on base_port + 2 with a genuinely paired device token.
        access_service = AccessService(data, native_relay=True)
        access_service.tunnel.enabled = True
        access_session = ClientSession(timeout=ClientTimeout(total=120, sock_connect=10), trust_env=False)
        access_service.session = access_session

        device_token = secrets.token_urlsafe(48)
        invite = access_service.store.invite(f"http://127.0.0.1:{access_service.port}")
        pair_req = access_service.store.request(invite["id"], "E2E iPhone 18 Pro", device_token)
        access_service.store.decide(pair_req["id"], True)
        device_id = pair_req["id"]

        access_app = public_application(access_service)

        @web.middleware
        async def access_telemetry(request: web.Request, handler):
            resp = await handler(request)
            if resp.status == 401:
                stats["auth_rejected_count"] += 1
            return resp

        access_app.middlewares.insert(0, access_telemetry)
        access_runner = web.AppRunner(access_app, access_log=None)
        await access_runner.setup()
        await web.TCPSite(access_runner, "127.0.0.1", access_service.port).start()

        # 5. Start real Go Deploy/relay + mac_proxy + client_proxy.
        relay_port = free_port()
        reg_key = "fullstack-e2e-reg-key-" + secrets.token_hex(8)
        relay_code = secrets.token_urlsafe(32)
        relay_proc = await asyncio.create_subprocess_exec(
            str(relay_bin),
            env={**os.environ, "BIND_ADDR": f"127.0.0.1:{relay_port}", "RELAY_REGISTRATION_KEY": reg_key},
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        mac_proxy = FaultTCPProxy("127.0.0.1", relay_port)
        client_proxy = FaultTCPProxy("127.0.0.1", relay_port)
        await mac_proxy.start()
        await client_proxy.start()

        # 6. Deterministic Mac responder watching real BridgeStore triggers -> real gateway._deliver_outbound.
        responder_stop = asyncio.Event()

        async def responder_loop() -> None:
            cursor = 0
            reply_idx = 0
            while not responder_stop.is_set():
                items, next_cursor, polled_runs = gateway.bridge.list_triggers(cursor)
                if polled_runs:
                    now = time.time()
                    with gateway.bridge.db:
                        for rid in polled_runs:
                            gateway.bridge.db.execute(
                                "UPDATE chat_runs SET status='started', updated_at=? WHERE run_id=? AND status='queued'",
                                (now, rid),
                            )
                    gateway.publish_live_state()
                for ev in items:
                    if ev.get("stream") != "chat":
                        continue
                    reply_idx += 1
                    thread_id = ev.get("thread_id") or "chat:main"
                    msg_id = str(ev.get("id") or "")
                    reply_text = _reply_for_user_text(str(ev.get("text") or ""))
                    res = gateway._deliver_outbound({
                        "id": f"e2e-out-{reply_idx}",
                        "kind": "reply",
                        "text": reply_text,
                        "channel": {"id": thread_id, "address": {"messageId": msg_id}},
                    })
                    if res.status != 200:
                        raise RuntimeError(f"gateway._deliver_outbound failed: status={res.status} body={res.text}")
                cursor = int(next_cursor)
                gateway._trigger_wakeup.clear()
                if gateway.bridge.db.execute("SELECT 1 FROM triggers WHERE seq > ? LIMIT 1", (cursor,)).fetchone():
                    continue
                wait_task = asyncio.create_task(gateway._trigger_wakeup.wait())
                stop_task = asyncio.create_task(responder_stop.wait())
                done, pending = await asyncio.wait({wait_task, stop_task}, timeout=0.05, return_when=asyncio.FIRST_COMPLETED)
                for p in pending:
                    p.cancel()
                    with suppress(asyncio.CancelledError):
                        await p

        responder_task = asyncio.create_task(responder_loop())

        # 7. Local control server for deterministic fault injection & Mac SQLite ground-truth assertions.
        ctl_app = web.Application()

        async def ctl_stats_handler(_req: web.Request) -> web.Response:
            return web.json_response(stats)

        async def ctl_cut_mac(_req: web.Request) -> web.Response:
            mac_proxy.blackhole = True
            await mac_proxy.sever_all()
            return web.json_response({"ok": True})

        async def ctl_restore_mac(_req: web.Request) -> web.Response:
            mac_proxy.blackhole = False
            return web.json_response({"ok": True})

        async def ctl_blackhole_client(_req: web.Request) -> web.Response:
            client_proxy.blackhole = True
            await client_proxy.sever_all()
            return web.json_response({"ok": True})

        async def ctl_restore_client(_req: web.Request) -> web.Response:
            client_proxy.blackhole = False
            return web.json_response({"ok": True})

        async def ctl_emit_offline_assistant(req: web.Request) -> web.Response:
            body = await req.json()
            key = str(body.get("key") or f"offline-catchup-{secrets.token_hex(4)}")
            mid = gateway.store.append_assistant(key, str(body["text"]), time.time())
            return web.json_response({"ok": True, "message_id": mid})

        async def ctl_assert_read(req: web.Request) -> web.Response:
            expected_seq = int((await req.json())["through_seq"])
            row = gateway.store.db.execute("SELECT through_seq FROM reads WHERE device=?", (device_id,)).fetchone()
            if not row or int(row[0]) != expected_seq:
                return web.json_response({"error": f"reads mismatch: got={row[0] if row else None} expected={expected_seq}"}, status=400)
            return web.json_response({"ok": True})

        async def ctl_assert_single_op(req: web.Request) -> web.Response:
            op = str((await req.json())["operation_id"])
            count = gateway.store.db.execute("SELECT COUNT(*) FROM messages WHERE operation_id=?", (op,)).fetchone()[0]
            if count != 1:
                return web.json_response({"error": f"expected 1 message row for op={op}, got {count}"}, status=400)
            return web.json_response({"ok": True, "count": count})

        async def ctl_assert_attachment(req: web.Request) -> web.Response:
            body = await req.json()
            sha, size = str(body["sha256"]), int(body["byte_count"])
            matches = list(gateway.attachment_assets.rglob(f"*{sha}*"))
            if not matches or not any(p.is_file() and p.stat().st_size == size for p in matches):
                return web.json_response({"error": f"attachment {sha} ({size}B) not found on disk under {gateway.attachment_assets}"}, status=400)
            return web.json_response({"ok": True})

        async def ctl_assert_feedback_and_lang(req: web.Request) -> web.Response:
            body = await req.json()
            mid, reaction, card_key = str(body["message_id"]), str(body["reaction"]), str(body["card_key"])
            expected_lang = str(body.get("expected_language") or "")
            rx = gateway.store.db.execute("SELECT reaction FROM chat_message_reactions WHERE message_id=?", (mid,)).fetchone()
            ch = gateway.store.db.execute(
                "SELECT disposition, status FROM chat_choice_states WHERE message_id=? AND card_key=?", (mid, card_key)
            ).fetchone()
            lang_file = data / "runtime/app-language.txt"
            lang_val = lang_file.read_text(encoding="utf-8").strip() if lang_file.is_file() else ""
            if not rx or rx[0] != reaction:
                return web.json_response({"error": f"reaction mismatch: {rx}"}, status=400)
            if not ch or ch[0] != "proceed" or ch[1] != "submitted":
                return web.json_response({"error": f"choice mismatch: {tuple(ch) if ch else None}"}, status=400)
            if not expected_lang or lang_val != expected_lang:
                return web.json_response({"error": f"language header mismatch: got={lang_val!r} expected={expected_lang!r}"}, status=400)
            return web.json_response({"ok": True, "language": lang_val})

        async def ctl_revoke_device(_req: web.Request) -> web.Response:
            access_service.store.revoke(device_id)
            stats["auth_rejected_count"] = 0
            return web.json_response({"ok": True})

        ctl_app.router.add_get("/ctl/stats", ctl_stats_handler)
        ctl_app.router.add_post("/ctl/cut_mac", ctl_cut_mac)
        ctl_app.router.add_post("/ctl/restore_mac", ctl_restore_mac)
        ctl_app.router.add_post("/ctl/blackhole_client", ctl_blackhole_client)
        ctl_app.router.add_post("/ctl/restore_client", ctl_restore_client)
        ctl_app.router.add_post("/ctl/emit_offline_assistant", ctl_emit_offline_assistant)
        ctl_app.router.add_post("/ctl/assert_read", ctl_assert_read)
        ctl_app.router.add_post("/ctl/assert_single_op", ctl_assert_single_op)
        ctl_app.router.add_post("/ctl/assert_attachment", ctl_assert_attachment)
        ctl_app.router.add_post("/ctl/assert_feedback_and_lang", ctl_assert_feedback_and_lang)
        ctl_app.router.add_post("/ctl/revoke_device", ctl_revoke_device)

        ctl_port = free_port()
        ctl_runner = web.AppRunner(ctl_app, access_log=None)
        await ctl_runner.setup()
        await web.TCPSite(ctl_runner, "127.0.0.1", ctl_port).start()

        client_dir = tmp / "iPhoneClient"
        client_dir.mkdir()

        driver_proc = None
        try:
            async with ClientSession() as probe_session:
                async with asyncio.timeout(5):
                    while True:
                        try:
                            async with probe_session.get(f"http://127.0.0.1:{relay_port}/healthz") as r:
                                if r.status == 200:
                                    break
                        except OSError:
                            pass
                        await asyncio.sleep(0.03)

            driver_proc = await asyncio.create_subprocess_exec(
                str(swift_bin),
                env={
                    **os.environ,
                    "MOMO_E2E_CTL_URL": f"http://127.0.0.1:{ctl_port}",
                    "MOMO_E2E_HOST_PROXY_URL": f"http://127.0.0.1:{mac_proxy.port}",
                    "MOMO_E2E_CLIENT_PROXY_URL": f"http://127.0.0.1:{client_proxy.port}",
                    "MOMO_E2E_RELAY_CODE": relay_code,
                    "MOMO_E2E_REG_KEY": reg_key,
                    "MOMO_E2E_ACCESS_PORT": str(access_service.port),
                    "MOMO_E2E_DEVICE_TOKEN": device_token,
                    "MOMO_E2E_WORKSPACE_ID": conn["workspace_id"],
                    "MOMO_E2E_ASSISTANT_ID": conn["assistant_id"],
                    "MOMO_E2E_INSTANCE_ID": conn["instance_id"],
                    "MOMO_E2E_CLIENT_DIR": str(client_dir),
                },
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
            )
            driver_comm = asyncio.create_task(driver_proc.communicate())
            done, _ = await asyncio.wait({driver_comm, responder_task}, timeout=60, return_when=asyncio.FIRST_COMPLETED)
            if responder_task in done and not driver_comm.done():
                driver_comm.cancel()
                with suppress(asyncio.CancelledError):
                    await driver_comm
                exc = responder_task.exception() if not responder_task.cancelled() else RuntimeError("responder_task cancelled unexpectedly")
                raise exc or RuntimeError("responder_task exited prematurely")
            if driver_comm not in done:
                driver_comm.cancel()
                with suppress(asyncio.CancelledError):
                    await driver_comm
                raise TimeoutError("Fullstack E2E driver timed out after 60s")
            out_b, err_b = driver_comm.result()
            out, err = out_b.decode(errors="replace"), err_b.decode(errors="replace")
            if driver_proc.returncode != 0:
                raise RuntimeError(f"Fullstack E2E driver failed (rc={driver_proc.returncode}):\nSTDOUT:\n{out}\nSTDERR:\n{err}")
            for line in out.strip().splitlines():
                print(" ", line)
            assert "FULLSTACK_E2E_ALL_7_OK" in out, out
            # Final ground-truth SQLite integrity check on Mac conversation DB.
            with sqlite3.connect(data / "runtime/conversation.sqlite") as db:
                msg_count = db.execute("SELECT COUNT(*) FROM messages").fetchone()[0]
                distinct_ids = db.execute("SELECT COUNT(DISTINCT id) FROM messages").fetchone()[0]
                assert msg_count >= 9 and msg_count == distinct_ids, f"Unexpected message integrity: total={msg_count} distinct={distinct_ids}"
            print(f"PASS: Full-stack Swift <-> Go <-> Python E2E verified ({msg_count} messages, 7/7 scenarios)")
        finally:
            if driver_proc is not None and driver_proc.returncode is None:
                with suppress(ProcessLookupError):
                    driver_proc.terminate()
                with suppress(Exception):
                    await asyncio.wait_for(driver_proc.wait(), timeout=5)
            responder_stop.set()
            if not responder_task.done():
                responder_task.cancel()
            responder_exc: BaseException | None = None
            try:
                await responder_task
            except asyncio.CancelledError:
                pass
            except BaseException as exc:
                responder_exc = exc
            for coro in (
                mac_proxy.stop(),
                client_proxy.stop(),
                ctl_runner.cleanup(),
                access_runner.cleanup(),
                access_service.tunnel.shutdown(),
                access_session.close(),
                ctx_runner.cleanup(),
                gw_runner.cleanup(),
            ):
                with suppress(Exception):
                    await coro
            for close_fn in (access_service.store.db.close, gateway.store.db.close, gateway.bridge.close):
                with suppress(Exception):
                    close_fn()
            if relay_proc.returncode is None:
                with suppress(ProcessLookupError):
                    relay_proc.terminate()
                with suppress(Exception):
                    await asyncio.wait_for(relay_proc.wait(), timeout=5)
            await asyncio.sleep(0.05)
            if responder_exc is not None and sys.exc_info()[0] is None:
                raise responder_exc


if __name__ == "__main__":
    asyncio.run(run_fullstack_e2e())
    print("ALL FULLSTACK DELIVERY E2E SCENARIOS PASSED")

import Foundation
import CryptoKit
import XCTest
@testable import MoMoAgentClient

final class RelayTests: XCTestCase {
    let code = Data(repeating: 7, count: 32).relayBase64URL

    func testNoPublicHTTPOrMalformedOriginOrSecret() throws {
        for origin in ["http://relay.example", "http://127.0.0.1:8787", "https://u:p@relay.example", "https://relay.example/c/token", "https://relay.example?code=secret"] {
            XCTAssertThrowsError(try RelayTransport(endpoint: URL(string: origin)!, code: code))
        }
        XCTAssertThrowsError(try RelayTransport(endpoint: URL(string: "https://relay.example")!, code: "short"))
        XCTAssertTrue(try RelayTransport(endpoint: URL(string: "https://relay.example")!, code: code).requiresExclusiveRouting)
    }

    func testRelayQRBindsCodeAndRequiresExclusiveTransport() async throws {
        let instance = UUID()
        var body: [String: Any] = ["version": 1, "application": "MoMoAgent", "invitation_id": UUID().uuidString,
            "instance_id": instance.uuidString, "endpoint": "https://relay.example", "network": "relay", "relay_code": code,
            "expires": Date().timeIntervalSince1970 + 120]
        func invitation() throws -> PairingInvitation {
            try PairingInvitation.parse(String(decoding: JSONSerialization.data(withJSONObject: body), as: UTF8.self))
        }
        let invite = try invitation()
        let connection = AgentConnection(workspaceID: UUID(), assistantID: UUID(), instanceID: instance,
            baseURL: invite.endpoint, network: "relay", relayCode: code)
        XCTAssertTrue(invite.canReuseCredential(from: connection))
        body["relay_code"] = Data(repeating: 8, count: 32).relayBase64URL
        XCTAssertFalse(try invitation().canReuseCredential(from: connection))
        body.removeValue(forKey: "relay_code")
        XCTAssertThrowsError(try invitation())
        do { _ = try await PairingClient(invitation: invite).request(name: "Fixture"); XCTFail("No plaintext fallback") }
        catch { XCTAssertTrue(error is PairingError) }
    }

    func testRequestLimitAndCrossOriginFailBeforeSending() async throws {
        let route = try RelayTransport(endpoint: URL(string: "https://relay.invalid")!, code: code)
        var request = URLRequest(url: URL(string: "https://other.invalid/v1/runs")!)
        do { _ = try await route.open(request); XCTFail() }
        catch { XCTAssertEqual(error as? RelayError, .invalidConfiguration) }
        request.url = URL(string: "https://relay.invalid/v1/runs")!
        request.httpBody = Data(repeating: 0, count: RelayTransport.maxRequestBodyBytes + 1)
        do { _ = try await route.open(request); XCTFail() }
        catch { XCTAssertEqual(error as? RelayError, .requestTooLarge) }

        // Chunked request framing: small bodies stay single-frame `hreq`, large bodies (>256 KiB) stream as hreq_start/hreq_chunk/hreq_end.
        var smallReq = URLRequest(url: URL(string: "https://relay.invalid/context/v1/audio/chunks")!)
        smallReq.httpMethod = "POST"
        smallReq.httpBody = Data(repeating: 0x41, count: 64 * 1024)
        let smallFrames = RelayTransport.buildRequestFrames(for: smallReq, id: "small-1")
        XCTAssertEqual(smallFrames.map(\.t), ["hreq"])

        var largeReq = URLRequest(url: URL(string: "https://relay.invalid/context/v1/audio/chunks/batch")!)
        largeReq.httpMethod = "POST"
        let largePayload = Data((0..<(1024 * 1024 + 777)).map { UInt8($0 & 0xFF) })
        largeReq.httpBody = largePayload
        let largeFrames = RelayTransport.buildRequestFrames(for: largeReq, id: "large-1")
        XCTAssertEqual(largeFrames.first?.t, "hreq_start")
        XCTAssertEqual(largeFrames.last?.t, "hreq_end")
        let chunkFrames = largeFrames.dropFirst().dropLast()
        XCTAssertGreaterThan(chunkFrames.count, 10)
        XCTAssertTrue(chunkFrames.allSatisfy { $0.t == "hreq_chunk" })
        let reassembled = chunkFrames.reduce(into: Data()) { acc, frame in
            if let b = frame.b, let raw = Data(base64Encoded: b) { acc.append(raw) }
        }
        XCTAssertEqual(reassembled, largePayload)

        // Bulk-lane chunking splits >64 KiB audio bodies into <=32 KiB chunks for mid-upload priority preemption.
        var bulkReq = URLRequest(url: URL(string: "https://relay.invalid/context/v1/audio/chunks")!)
        bulkReq.httpMethod = "POST"
        let bulkPayload = Data((0..<(128 * 1024 + 19)).map { UInt8(($0 * 7) & 0xFF) })
        bulkReq.httpBody = bulkPayload
        let bulkFrames = Array(RelayTransport.lazyRequestFrames(
            for: bulkReq, id: "bulk-1",
            singleFrameLimit: RelayTransport.bulkSingleFrameBodyLimit,
            chunkSize: RelayTransport.bulkRequestChunkSize
        ))
        XCTAssertEqual(bulkFrames.first?.t, "hreq_start")
        XCTAssertEqual(bulkFrames.last?.t, "hreq_end")
        let bulkChunks = bulkFrames.dropFirst().dropLast()
        XCTAssertEqual(bulkChunks.count, 5)
        XCTAssertTrue(bulkChunks.allSatisfy { $0.t == "hreq_chunk" })
        let bulkReassembled = bulkChunks.reduce(into: Data()) { acc, frame in
            if let b = frame.b, let raw = Data(base64Encoded: b) {
                XCTAssertLessThanOrEqual(raw.count, RelayTransport.bulkRequestChunkSize)
                acc.append(raw)
            }
        }
        XCTAssertEqual(bulkReassembled, bulkPayload)
    }

    func testRelayPingPolicySkipsDuringActiveTrafficAndRequiresTwoConsecutiveMisses() {
        let policy = RelayPingPolicy.default
        let base = ContinuousClock.now

        // Recent inbound data (< 15s for default 20s * 0.75) suppresses redundant control pings.
        XCTAssertEqual(
            policy.action(lastInboundAt: base, now: base.advanced(by: .seconds(10))),
            .skipDueToRecentTraffic
        )
        XCTAssertEqual(
            policy.action(lastInboundAt: base, now: base.advanced(by: .seconds(16))),
            .sendPing
        )

        // First ping timeout with no inbound data schedules a fast 3s confirmation re-probe without fencing.
        var misses = 0
        let ping1Start = base.advanced(by: .seconds(20))
        let firstMiss = policy.evaluateMiss(
            consecutiveMisses: &misses,
            lastInboundAt: base,
            pingStartedAt: ping1Start
        )
        XCTAssertEqual(misses, 1)
        XCTAssertEqual(firstMiss, .retryQuickly(after: .seconds(3)))

        // Inbound encrypted data arriving while a ping was in flight clears the miss counter.
        let rescued = policy.evaluateMiss(
            consecutiveMisses: &misses,
            lastInboundAt: ping1Start.advanced(by: .seconds(2)),
            pingStartedAt: ping1Start
        )
        XCTAssertEqual(misses, 0)
        XCTAssertEqual(rescued, .retryQuickly(after: .seconds(20)))

        // Two consecutive misses with no inbound frames fence the dead session.
        let ping2Start = base.advanced(by: .seconds(50))
        XCTAssertEqual(
            policy.evaluateMiss(consecutiveMisses: &misses, lastInboundAt: base, pingStartedAt: ping2Start),
            .retryQuickly(after: .seconds(3))
        )
        XCTAssertEqual(misses, 1)
        XCTAssertEqual(
            policy.evaluateMiss(
                consecutiveMisses: &misses,
                lastInboundAt: base,
                pingStartedAt: ping2Start.advanced(by: .seconds(11))
            ),
            .fenceSession
        )
        XCTAssertEqual(misses, 2)
    }

    func testNativeCipherRejectsForgedConfirmationAndReplayedResponse() throws {
        var client = RelayCipher(code: code)
        let hello = client.hello()
        let server = P256.KeyAgreement.PrivateKey()
        let serverNonce = Data(repeating: 9, count: 16)
        let clientPublic = try XCTUnwrap(Data(relayBase64URL: hello.epk!))
        let clientNonce = try XCTUnwrap(Data(relayBase64URL: hello.n!))
        let shared = try server.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: clientPublic))
        let transcript = Data(SHA256.hash(data: Data("relay-e2e/v1".utf8) + clientPublic + server.publicKey.x963Representation + clientNonce + serverNonce))
        func key(_ label: String) -> SymmetricKey {
            shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(code.utf8),
                sharedInfo: Data((label + "|").utf8) + transcript, outputByteCount: 32)
        }
        var response = RelayFrame(t: "hi", epk: server.publicKey.x963Representation.relayBase64URL,
                                  n: serverNonce.relayBase64URL, cr: Data(repeating: 0, count: 32).relayBase64URL)
        XCTAssertThrowsError(try client.accept(response))
        response.cr = key("confirm-r").withUnsafeBytes { Data($0).relayBase64URL }
        let confirmation = try client.accept(response)
        XCTAssertEqual(confirmation.ci, key("confirm-i").withUnsafeBytes { Data($0).relayBase64URL })
        let body = try JSONEncoder().encode(RelayFrame(t: "hres", id: "fixture", status: 200))
        let sealed = try AES.GCM.seal(body, using: key("s2c"), nonce: AES.GCM.Nonce(data: Data(repeating: 0, count: 12)))
        let wire = try XCTUnwrap(sealed.combined)
        XCTAssertEqual(try client.open(wire).status, 200)
        XCTAssertThrowsError(try client.open(wire))
    }

    func testNativeClientAgainstUpstreamRelayAndPythonResponder() async throws {
        guard let path = ProcessInfo.processInfo.environment["MOMO_RELAY_FIXTURE"] else {
            throw XCTSkip("Run serve_relay_interop_fixture.py against an upstream checkout")
        }
        struct Fixture: Decodable { let endpoint: URL; let code: String }
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let route = try RelayTransport(endpoint: fixture.endpoint, code: fixture.code, allowInsecureLoopback: true)
        func request(_ path: String) -> URLRequest {
            var value = URLRequest(url: fixture.endpoint.appendingPathComponent(path))
            value.setValue("Bearer fixture-phone", forHTTPHeaderField: "Authorization")
            return value
        }
        func open(_ request: URLRequest) async throws -> AgentByteStream {
            let response = try await route.open(request)
            return try XCTUnwrap(response)
        }
        var post = request("v1/runs"); post.httpMethod = "POST"
        post.httpBody = Data("{\"input\":\"中文往返\"}".utf8)
        post.setValue("original-operation", forHTTPHeaderField: "Idempotency-Key")
        let response = try await open(post)
        XCTAssertEqual(response.status, 201)
        var body = Data()
        for try await chunk in response.chunks { body.append(chunk) }
        XCTAssertEqual(body, post.httpBody)
        var events = request("v1/runs/fixture/events")
        events.setValue("7", forHTTPHeaderField: "Last-Event-ID")
        let stream = try await open(events)
        XCTAssertEqual(stream.contentType, "text/event-stream")
        var chunks = [Data]()
        for try await chunk in stream.chunks { chunks.append(chunk) }
        XCTAssertGreaterThanOrEqual(chunks.count, 2, "SSE must arrive incrementally")
        XCTAssertEqual(String(decoding: chunks.reduce(Data(), +), as: UTF8.self), "id: 8\ndata: first\n\nid: 9\ndata: second\n\n")
        let after = try await open(request("v1/capabilities"))
        XCTAssertEqual(after.status, 200)
        after.cancel()
        var unauthorized = request("v1/capabilities")
        unauthorized.setValue("Bearer wrong", forHTTPHeaderField: "Authorization")
        let denied = try await open(unauthorized)
        XCTAssertEqual(denied.status, 401)
        denied.cancel()
        let identity = try await open(request("pair/identity"))
        var identityData = Data()
        for try await chunk in identity.chunks { identityData.append(chunk) }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: identityData) as? [String: Any])
        let requests = try XCTUnwrap(object["requests"] as? [[String: Any]])
        XCTAssertTrue(requests.contains { $0["operation"] as? String == "original-operation" })
        XCTAssertTrue(requests.contains { $0["cursor"] as? String == "7" })
    }

    func testResponderCipherRoundTripAuthRejectionAndReplayProtection() throws {
        var initiator = RelayCipher(code: code)
        var responder = RelayResponderCipher(code: code)
        XCTAssertEqual(RelayResponderCipher.routingToken(code: code), RelayCipher.routingToken(code: code))
        XCTAssertEqual(RelayResponderCipher.tokenHash(code: code).count, 64)

        let clientHello = initiator.hello()
        let serverHello = try XCTUnwrap(try responder.handshake(clientHello))
        XCTAssertEqual(serverHello.t, "hi")
        XCTAssertFalse(responder.isReady)

        // Wrong client confirmation must be rejected.
        var badResponder = responder
        let forgedOK = RelayFrame(t: "ok", ci: Data(repeating: 0, count: 32).relayBase64URL)
        XCTAssertThrowsError(try badResponder.handshake(forgedOK))

        // Valid confirmation completes mutual auth.
        let clientOK = try initiator.accept(serverHello)
        XCTAssertNil(try responder.handshake(clientOK))
        XCTAssertTrue(responder.isReady)

        // Bidirectional seal/open + strict anti-replay.
        let reqWire = try initiator.seal(RelayFrame(t: "hreq", id: "req-1", method: "GET", path: "/v1/capabilities"))
        let openedReq = try responder.open(reqWire)
        XCTAssertEqual(openedReq.t, "hreq")
        XCTAssertEqual(openedReq.path, "/v1/capabilities")
        XCTAssertThrowsError(try responder.open(reqWire))

        let resWire = try responder.seal(RelayFrame(t: "hres", id: "req-1", status: 200))
        let openedRes = try initiator.open(resWire)
        XCTAssertEqual(openedRes.status, 200)
        XCTAssertThrowsError(try initiator.open(resWire))
    }

    func testNativeRelayHostConfigValidationPathSanitizationAndBackoff() throws {
        XCTAssertThrowsError(try NativeRelayHost.Configuration(
            endpoint: URL(string: "http://relay.example.com")!,
            code: code,
            localPort: 8767
        ))
        XCTAssertThrowsError(try NativeRelayHost.Configuration(
            endpoint: URL(string: "https://relay.example.com/subpath")!,
            code: code,
            localPort: 8767
        ))
        XCTAssertThrowsError(try NativeRelayHost.Configuration(
            endpoint: URL(string: "https://relay.example.com")!,
            code: code,
            localPort: 0
        ))
        let valid = try NativeRelayHost.Configuration(
            endpoint: URL(string: "https://relay.example.com")!,
            code: code,
            registrationKey: "secret",
            localPort: 8767
        )
        XCTAssertEqual(valid.localPort, 8767)

        XCTAssertTrue(NativeRelayHost.allowedRequestHeaders.contains("x-momo-connection-attempt"))
        XCTAssertTrue(NativeRelayHost.allowedResponseHeaders.contains("content-length"))
        XCTAssertTrue(NativeRelayHost.allowedResponseHeaders.contains("accept-ranges"))
        XCTAssertTrue(NativeRelayHost.allowedResponseHeaders.contains("content-range"))
        XCTAssertTrue(NativeRelayHost.isValidLocalPath("/v1/capabilities"))
        XCTAssertTrue(NativeRelayHost.isValidLocalPath("/momo/v1/conversation/subscribe?after=0"))
        XCTAssertFalse(NativeRelayHost.isValidLocalPath(""))
        XCTAssertFalse(NativeRelayHost.isValidLocalPath("//evil.example/v1"))
        XCTAssertFalse(NativeRelayHost.isValidLocalPath("/v1/capabilities#frag"))
        XCTAssertFalse(NativeRelayHost.isValidLocalPath("/v1\\escape"))
        XCTAssertFalse(NativeRelayHost.isValidLocalPath("/v1/bad\r\nHeader: x"))

        // Stability-window backoff: brief connect doubles; >= 30s sustained uptime resets to 1s.
        let brief = NativeRelayHost.nextRetryDelay(currentDelay: 4.0, connectedDuration: 5.0)
        XCTAssertEqual(brief.next, 8.0, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(brief.sleep, 3.0)
        XCTAssertLessThanOrEqual(brief.sleep, 5.0)

        let stable = NativeRelayHost.nextRetryDelay(currentDelay: 32.0, connectedDuration: 35.0)
        XCTAssertEqual(stable.next, 2.0, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(stable.sleep, 0.75)
        XCTAssertLessThanOrEqual(stable.sleep, 1.25)
    }

    func testRelayTransportHandleNetworkPathChangeAndNativeHostEndToEnd() async throws {
        // 1. Verify RelayTransport.handleNetworkPathChange safely fences or ignores no-op updates.
        let idleRelay = try RelayTransport(endpoint: URL(string: "https://relay.invalid")!, code: code)
        await idleRelay.handleNetworkPathChange(shouldReset: false)
        await idleRelay.handleNetworkPathChange(shouldReset: true)

        // 2. Full E2E: NativeRelayHost (Swift URLSessionWebSocketTask + CryptoKit) <-> real Go Deploy/relay
        //    <-> RelayTransport (Swift iOS client) <-> local mock Mac HTTP/SSE backend.
        #if os(macOS)
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // MoMoAgentClientTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // MoMoAgentAgentClient
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // repo root
        let deployRelayDir = repoRoot.appendingPathComponent("Deploy/relay")
        guard FileManager.default.fileExists(atPath: deployRelayDir.appendingPathComponent("server.go").path),
              let goPath = ["/opt/homebrew/bin/go", "/usr/local/bin/go", "/usr/bin/go"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("momo-native-relay-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let relayBin = tmpDir.appendingPathComponent("momo-relay")
        let build = Process()
        build.executableURL = URL(fileURLWithPath: goPath)
        build.currentDirectoryURL = deployRelayDir
        build.arguments = ["build", "-o", relayBin.path, "."]
        try build.run()
        build.waitUntilExit()
        XCTAssertEqual(build.terminationStatus, 0, "Failed to build Deploy/relay Go server")

        // Start a minimal local Python HTTP/SSE backend standing in for access_server.py on 127.0.0.1.
        let backendPort = try Self.pickFreePort()
        let relayPort = try Self.pickFreePort()
        let regKey = "native-swift-e2e-key"
        let backendScript = tmpDir.appendingPathComponent("backend.py")
        try """
        import hashlib, json, sys, time
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            def log_message(self, *args): pass
            def do_GET(self):
                if self.path == "/v1/capabilities":
                    body = json.dumps({
                        "ok": True,
                        "host": "native-swift",
                        "lang": self.headers.get("X-MoMo-Language"),
                        "prefetch": self.headers.get("X-MoMo-Prefetch"),
                        "evil": self.headers.get("X-Evil-Header"),
                    }).encode()
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                elif self.path.startswith("/momo/v1/conversation/subscribe"):
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.send_header("Cache-Control", "no-store")
                    self.send_header("Connection", "close")
                    self.end_headers()
                    for idx in (1, 2):
                        self.wfile.write(f"id: {idx}\\ndata: tick-{idx}\\n\\n".encode())
                        self.wfile.flush()
                        time.sleep(0.08)
                elif self.path == "/v1/large-download":
                    raw = bytes((i & 0xFF) for i in range(1500 * 1024 + 37))
                    self.send_response(200)
                    self.send_header("Content-Type", "application/octet-stream")
                    self.send_header("Content-Length", str(len(raw)))
                    self.end_headers()
                    for off in range(0, len(raw), 4096):
                        self.wfile.write(raw[off:off+4096])
                        self.wfile.flush()
                else:
                    self.send_response(404)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
            def do_POST(self):
                n = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(n) if n > 0 else b""
                digest = hashlib.sha256(raw).hexdigest()
                body = json.dumps({"bytes": len(raw), "sha256": digest, "idem": self.headers.get("Idempotency-Key", "")}).encode()
                self.send_response(201)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
        """.write(to: backendScript, atomically: true, encoding: .utf8)

        let backendProc = Process()
        backendProc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        backendProc.arguments = [backendScript.path, String(backendPort)]
        try backendProc.run()
        defer { backendProc.terminate(); backendProc.waitUntilExit() }

        let relayProc = Process()
        relayProc.executableURL = relayBin
        var env = ProcessInfo.processInfo.environment
        env["BIND_ADDR"] = "127.0.0.1:\(relayPort)"
        env["RELAY_REGISTRATION_KEY"] = regKey
        relayProc.environment = env
        try relayProc.run()
        defer { relayProc.terminate(); relayProc.waitUntilExit() }

        let relayEndpoint = URL(string: "http://127.0.0.1:\(relayPort)")!
        try await Self.waitForHTTP200(relayEndpoint.appendingPathComponent("healthz"))
        try await Self.waitForHTTP200(URL(string: "http://127.0.0.1:\(backendPort)/v1/capabilities")!)

        let hostConfig = try NativeRelayHost.Configuration(
            endpoint: relayEndpoint,
            code: code,
            registrationKey: regKey,
            localPort: backendPort,
            allowInsecureLoopback: true
        )
        let host = NativeRelayHost(configuration: hostConfig)
        await host.start()
        defer { Task { await host.stop() } }

        // Wait for NativeRelayHost to register and report "connected".
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            let snap = await host.currentSnapshot()
            if snap.state == "connected" { break }
            XCTAssertLessThan(ContinuousClock.now, deadline, "NativeRelayHost failed to connect: \(snap)")
            try await Task.sleep(for: .milliseconds(50))
        }

        let gate = TransportPriorityGate(maxHold: .seconds(5))
        let client = try RelayTransport(endpoint: relayEndpoint, code: code, allowInsecureLoopback: true, priorityGate: gate)
        defer { Task { await client.suspend() } }
        func openStream(_ req: URLRequest) async throws -> AgentByteStream {
            let opened = try await client.open(req)
            return try XCTUnwrap(opened)
        }

        // A. Simple GET through NativeRelayHost -> backend establishes the persistent E2EE session
        //    and exercises NativeRelayHost's runtime request header allowlist (forwards X-MoMo-Language, strips unknown).
        let warmBefore = await client.hasWarmSession
        XCTAssertFalse(warmBefore)
        var capReq = URLRequest(url: relayEndpoint.appendingPathComponent("v1/capabilities"))
        capReq.setValue("ja", forHTTPHeaderField: "X-MoMo-Language")
        capReq.setValue("should-be-stripped", forHTTPHeaderField: "X-Evil-Header")
        let capStream = try await openStream(capReq)
        XCTAssertEqual(capStream.status, 200)
        var capData = Data()
        for try await chunk in capStream.chunks { capData.append(chunk) }
        let capJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: capData) as? [String: Any])
        XCTAssertEqual(capJSON["host"] as? String, "native-swift")
        XCTAssertEqual(capJSON["lang"] as? String, "ja", "NativeRelayHost must forward allowlisted X-MoMo-Language")
        XCTAssertTrue(capJSON["evil"] == nil || capJSON["evil"] is NSNull, "NativeRelayHost must strip non-allowlisted headers")
        let warmAfterOpen = await client.hasWarmSession
        XCTAssertTrue(warmAfterOpen)
        // Bulk lane must remain lazy until deferrable background traffic actually arrives.
        let roomsAfterInteractiveOnly = (await host.currentSnapshot()).activeRooms
        XCTAssertEqual(roomsAfterInteractiveOnly, 1, "Pure interactive traffic should keep only 1 Relay room")

        // A2. Synchronous markNeedsReset() fences the stale room immediately on the very next open() (no sleep needed).
        client.markNeedsReset()
        let afterResetStream = try await openStream(capReq)
        XCTAssertEqual(afterResetStream.status, 200)
        afterResetStream.cancel()

        // B. 700 KiB chunked E2EE POST upload through NativeRelayHost -> backend opens the isolated bulk lane.
        let payload = Data((0..<(700 * 1024 + 13)).map { UInt8($0 & 0xFF) })
        let expectedHash = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        var uploadReq = URLRequest(url: relayEndpoint.appendingPathComponent("context/v1/audio/chunks/batch"))
        uploadReq.httpMethod = "POST"
        uploadReq.httpBody = payload
        uploadReq.setValue("idem-chunked-1", forHTTPHeaderField: "Idempotency-Key")
        let uploadStream = try await openStream(uploadReq)
        XCTAssertEqual(uploadStream.status, 201)
        var uploadData = Data()
        for try await chunk in uploadStream.chunks { uploadData.append(chunk) }
        let uploadJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: uploadData) as? [String: Any])
        XCTAssertEqual(uploadJSON["bytes"] as? Int, payload.count)
        XCTAssertEqual(uploadJSON["sha256"] as? String, expectedHash)
        XCTAssertEqual(uploadJSON["idem"] as? String, "idem-chunked-1")
        let roomsAfterBulk = (await host.currentSnapshot()).activeRooms
        XCTAssertEqual(roomsAfterBulk, 2, "Deferrable /context/* bulk upload must isolate onto a separate Relay room")

        // B2. X-MoMo-Prefetch: 1 must pass through NativeRelayHost allowlist and route via bulk lane,
        //     and a paused bulk upload cancelled mid-gate must NOT fence bulkPool.
        var prefetchReq = URLRequest(url: relayEndpoint.appendingPathComponent("v1/capabilities"))
        prefetchReq.setValue("1", forHTTPHeaderField: "X-MoMo-Prefetch")
        let prefetchStream = try await openStream(prefetchReq)
        XCTAssertEqual(prefetchStream.status, 200)
        var prefetchData = Data()
        for try await chunk in prefetchStream.chunks { prefetchData.append(chunk) }
        let prefetchJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: prefetchData) as? [String: Any])
        XCTAssertEqual(prefetchJSON["prefetch"] as? String, "1", "NativeRelayHost must preserve X-MoMo-Prefetch header")

        await gate.setForegroundChatSyncActive(true)
        var gatedUpload = URLRequest(url: relayEndpoint.appendingPathComponent("context/v1/audio/chunks/batch"))
        gatedUpload.httpMethod = "POST"
        gatedUpload.httpBody = Data(repeating: 0x33, count: 128 * 1024)
        gatedUpload.setValue("idem-cancel-gated", forHTTPHeaderField: "Idempotency-Key")
        let gatedTask = Task { try await client.open(gatedUpload) }
        try await Task.sleep(for: .milliseconds(80))
        gatedTask.cancel()
        do { _ = try await gatedTask.value; XCTFail("Cancelled gated upload must throw") }
        catch { XCTAssertTrue(error is CancellationError) }
        await gate.setForegroundChatSyncActive(false)
        // Verify bulkPool remained healthy (not fenced) after single-request cancellation while gated.
        let postCancelPrefetch = try await openStream(prefetchReq)
        XCTAssertEqual(postCancelPrefetch.status, 200)
        postCancelPrefetch.cancel()

        // C. Incremental SSE stream through NativeRelayHost.
        let sseReq = URLRequest(url: URL(string: "\(relayEndpoint.absoluteString)/momo/v1/conversation/subscribe?after=0")!)
        let sseStream = try await openStream(sseReq)
        XCTAssertEqual(sseStream.status, 200)
        XCTAssertEqual(sseStream.contentType, "text/event-stream")
        var sseChunks: [Data] = []
        for try await chunk in sseStream.chunks { sseChunks.append(chunk) }
        XCTAssertGreaterThanOrEqual(sseChunks.count, 2, "SSE chunks must flush incrementally")
        XCTAssertEqual(String(decoding: sseChunks.reduce(Data(), +), as: UTF8.self), "id: 1\ndata: tick-1\n\nid: 2\ndata: tick-2\n\n")

        // D. NativeRelayHost.wake() + RelayTransport.handleNetworkPathChange(shouldReset: true) recover cleanly.
        await host.wake()
        await client.handleNetworkPathChange(shouldReset: true)
        let wakeDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            let snap = await host.currentSnapshot()
            if snap.state == "connected" && snap.reconnectCount >= 1 { break }
            XCTAssertLessThan(ContinuousClock.now, wakeDeadline, "NativeRelayHost failed to reconnect after wake(): \(snap)")
            try await Task.sleep(for: .milliseconds(50))
        }
        let afterWake = try await openStream(capReq)
        XCTAssertEqual(afterWake.status, 200)
        afterWake.cancel()
        let roomsAfterWakeReset = (await host.currentSnapshot()).activeRooms
        XCTAssertEqual(roomsAfterWakeReset, 1, "handleNetworkPathChange(shouldReset: true) must reset bulkPool too")

        // E. 1.5 MiB bursty loopback download (375+ small writes > old 256 cap) exercises LoopbackHTTPBridge backpressure.
        let largeReq = URLRequest(url: relayEndpoint.appendingPathComponent("v1/large-download"))
        let largeStream = try await openStream(largeReq)
        XCTAssertEqual(largeStream.status, 200)
        var downloaded = Data()
        for try await chunk in largeStream.chunks { downloaded.append(chunk) }
        XCTAssertEqual(downloaded.count, 1500 * 1024 + 37)

        // F. Wrong registration key (close code 4003) stops cleanly in `needs_setup` without infinite retries.
        let badKeyConfig = try NativeRelayHost.Configuration(
            endpoint: relayEndpoint,
            code: Data(repeating: 19, count: 32).relayBase64URL,
            registrationKey: "wrong-key",
            localPort: backendPort,
            allowInsecureLoopback: true
        )
        let badKeyHost = NativeRelayHost(configuration: badKeyConfig)
        await badKeyHost.start()
        defer { Task { await badKeyHost.stop() } }
        let badKeyDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            let snap = await badKeyHost.currentSnapshot()
            if snap.state == "needs_setup" { break }
            XCTAssertLessThan(ContinuousClock.now, badKeyDeadline, "Wrong registration key must enter needs_setup; got \(snap)")
            try await Task.sleep(for: .milliseconds(50))
        }
        let badKeySnap = await badKeyHost.currentSnapshot()
        XCTAssertEqual(badKeySnap.reconnectCount, 0)

        // G. Preemption by a second agent with the same room code (close code 4000) stops original host in `needs_setup`.
        let preemptor = NativeRelayHost(configuration: hostConfig)
        await preemptor.start()
        defer { Task { await preemptor.stop() } }
        let preemptDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            let origSnap = await host.currentSnapshot()
            let newSnap = await preemptor.currentSnapshot()
            if origSnap.state == "needs_setup" && newSnap.state == "connected" { break }
            XCTAssertLessThan(ContinuousClock.now, preemptDeadline, "Preempted host must stop in needs_setup; orig=\(origSnap) new=\(newSnap)")
            try await Task.sleep(for: .milliseconds(50))
        }

        // H. Verify restartability after stop().
        await preemptor.stop()
        let stoppedSnap = await preemptor.currentSnapshot()
        XCTAssertEqual(stoppedSnap.state, "stopped")
        await preemptor.start()
        let restartDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            let snap = await preemptor.currentSnapshot()
            if snap.state == "connected" { break }
            XCTAssertLessThan(ContinuousClock.now, restartDeadline, "Host must be cleanly restartable after stop(); got \(snap)")
            try await Task.sleep(for: .milliseconds(50))
        }
        await client.handleNetworkPathChange(shouldReset: true)
        let afterRestart = try await openStream(capReq)
        XCTAssertEqual(afterRestart.status, 200)
        afterRestart.cancel()

        await preemptor.stop()
        await host.stop()
        #endif
    }

    func testRelayAsyncLockFIFOCoalescingAndDrainWhileHeld() async throws {
        // 1. Mutual exclusion and strict FIFO handoff across concurrent waiters.
        final class Tracker: @unchecked Sendable {
            private let mu = NSLock()
            private var order: [Int] = [], active = 0, maxConcurrent = 0
            func enter(_ id: Int) { mu.withLock { active += 1; maxConcurrent = max(maxConcurrent, active); order.append(id) } }
            func leave() { mu.withLock { active -= 1 } }
            func snapshot() -> (maxConcurrent: Int, order: [Int]) { mu.withLock { (maxConcurrent, order) } }
        }
        let lock = RelayAsyncLock()
        let tracker = Tracker()

        await lock.acquire()
        let t1 = Task {
            await lock.acquire()
            tracker.enter(1)
            try? await Task.sleep(for: .milliseconds(25))
            tracker.leave()
            lock.release()
        }
        try await Task.sleep(for: .milliseconds(15))
        let t2 = Task {
            await lock.acquire()
            tracker.enter(2)
            tracker.leave()
            lock.release()
        }
        try await Task.sleep(for: .milliseconds(15))
        lock.release()
        await t1.value
        await t2.value
        let snap = tracker.snapshot()
        XCTAssertEqual(snap.maxConcurrent, 1, "RelayAsyncLock must never allow concurrent holders")
        XCTAssertEqual(snap.order, [1, 2], "RelayAsyncLock must hand off strictly FIFO")

        // 2. Calling drain() while the lock is held must immediately unblock waiting tasks
        //    and keep post-drain acquire()/release() permanently non-blocking.
        let heldLock = RelayAsyncLock()
        await heldLock.acquire()
        let w1 = Task { await heldLock.acquire(); return 1 }
        let w2 = Task { await heldLock.acquire(); return 2 }
        try await Task.sleep(for: .milliseconds(25))
        heldLock.drain()

        let results = try await withThrowingTaskGroup(of: Int.self) { group in
            group.addTask { await w1.value }
            group.addTask { await w2.value }
            group.addTask {
                try await Task.sleep(for: .seconds(2))
                throw URLError(.timedOut)
            }
            var got: [Int] = []
            for try await v in group {
                got.append(v)
                if got.count == 2 { group.cancelAll(); break }
            }
            return got.sorted()
        }
        XCTAssertEqual(results, [1, 2], "drain() while held must immediately unblock all waiters")
        await heldLock.acquire()
        heldLock.release()

        // 3. High-priority waiters must strictly preempt queued low-priority waiters while remaining FIFO within each class.
        let prioLock = RelayAsyncLock()
        let prioTracker = Tracker()
        await prioLock.acquire()
        let low1 = Task { await prioLock.acquire(highPriority: false); prioTracker.enter(10); prioTracker.leave(); prioLock.release() }
        try await Task.sleep(for: .milliseconds(10))
        let low2 = Task { await prioLock.acquire(highPriority: false); prioTracker.enter(11); prioTracker.leave(); prioLock.release() }
        try await Task.sleep(for: .milliseconds(10))
        let high1 = Task { await prioLock.acquire(highPriority: true); prioTracker.enter(1); prioTracker.leave(); prioLock.release() }
        try await Task.sleep(for: .milliseconds(10))
        let high2 = Task { await prioLock.acquire(highPriority: true); prioTracker.enter(2); prioTracker.leave(); prioLock.release() }
        try await Task.sleep(for: .milliseconds(10))
        prioLock.release()
        await low1.value; await low2.value; await high1.value; await high2.value
        let prioSnap = prioTracker.snapshot()
        XCTAssertEqual(prioSnap.maxConcurrent, 1)
        XCTAssertEqual(prioSnap.order, [1, 2, 10, 11], "High-priority waiters must drain FIFO ahead of low-priority waiters")

        // 4. Bounded fairness: sustained high-priority arrivals must yield 1 slot to low-priority waiters after maxConsecutiveHigh,
        //    and drain() must unblock both highWaiters and lowWaiters cleanly.
        let fairLock = RelayAsyncLock(maxConsecutiveHigh: 2)
        let fairTracker = Tracker()
        await fairLock.acquire()
        let fLow = Task { await fairLock.acquire(highPriority: false); fairTracker.enter(99); fairTracker.leave(); fairLock.release() }
        try await Task.sleep(for: .milliseconds(10))
        let fH1 = Task { await fairLock.acquire(highPriority: true); fairTracker.enter(1); fairTracker.leave(); fairLock.release() }
        let fH2 = Task { await fairLock.acquire(highPriority: true); fairTracker.enter(2); fairTracker.leave(); fairLock.release() }
        let fH3 = Task { await fairLock.acquire(highPriority: true); fairTracker.enter(3); fairTracker.leave(); fairLock.release() }
        try await Task.sleep(for: .milliseconds(15))
        fairLock.release()
        await fLow.value; await fH1.value; await fH2.value; await fH3.value
        let fairOrder = fairTracker.snapshot().order
        XCTAssertEqual(fairOrder.count, 4)
        XCTAssertEqual(fairOrder[2], 99, "Low-priority waiter must be granted after maxConsecutiveHigh=2 high grants (got \(fairOrder))")

        let dualDrain = RelayAsyncLock()
        await dualDrain.acquire()
        let dHigh = Task { await dualDrain.acquire(highPriority: true); return 1 }
        let dLow = Task { await dualDrain.acquire(highPriority: false); return 2 }
        try await Task.sleep(for: .milliseconds(15))
        dualDrain.drain()
        let drained = [await dHigh.value, await dLow.value].sorted()
        XCTAssertEqual(drained, [1, 2], "drain() must unblock both highWaiters and lowWaiters")
    }

    #if os(macOS)
    private static func pickFreePort() throws -> Int {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    private static func waitForHTTP200(_ url: URL) async throws {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.timeoutIntervalForRequest = 1
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if let (_, resp) = try? await session.data(from: url),
               (resp as? HTTPURLResponse)?.statusCode == 200 {
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Timed out waiting for \(url)")
    }
    #endif
}

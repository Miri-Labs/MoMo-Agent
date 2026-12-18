import Foundation
import XCTest
@testable import MoMoAgentClient

final class DiagnosticsUploadTests: XCTestCase {
    private final class CapturingTransport: AgentTransport, @unchecked Sendable {
        let responseBody: Data
        let status: Int
        private let lock = NSLock()
        private var requests: [URLRequest] = []

        init(status: Int = 200, body: String) {
            self.status = status
            self.responseBody = Data(body.utf8)
        }

        var capturedRequests: [URLRequest] {
            lock.withLock { requests }
        }

        func open(_ request: URLRequest) async throws -> AgentByteStream? {
            lock.withLock { requests.append(request) }
            let body = responseBody
            return AgentByteStream(
                status: status,
                contentType: "application/json",
                retryAfter: nil,
                chunks: AsyncThrowingStream { continuation in
                    continuation.yield(body)
                    continuation.finish()
                },
                cancel: {}
            )
        }
    }

    private final class StateBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ initial: T) { value = initial }
        func withLock<R>(_ body: (inout T) -> R) -> R {
            lock.withLock { body(&value) }
        }
    }

    private func makeDualResult(bundleID: String = "MOMO-7K4P-9X2M") -> DiagnosticsUploadResult {
        DiagnosticsUploadResult(
            ok: true,
            bundleID: bundleID,
            uploadedAt: "2026-12-18T15:00:00Z",
            expiresAt: "2027-01-01T15:00:00Z",
            sizeBytes: 12345,
            sha256: "deadbeef",
            includedFiles: [
                "summary.json",
                "logs/desktop-momo_agent.log",
                "logs/client-diagnostics.json",
                "logs/client/ios-network-timing.json",
            ],
            gateway: "https://diag.momoagent.im",
            includedSides: ["ios", "mac"]
        )
    }

    func testUploadDiagnosticsAttachesIdempotencyKeyClientLogsAndSixtySecondTimeout() async throws {
        let json = """
        {
          "ok": true,
          "bundle_id": "MOMO-7K4P-9X2M",
          "uploaded_at": "2026-12-18T13:20:00Z",
          "expires_at": "2027-01-01T13:20:00Z",
          "size_bytes": 12345,
          "sha256": "deadbeef",
          "included_files": ["summary.json", "logs/desktop-momo_agent.log", "logs/client/ios-network-timing.json"],
          "included_sides": ["ios", "mac"],
          "gateway": "https://diag.momoagent.im"
        }
        """
        let transport = CapturingTransport(status: 200, body: json)
        let client = try AgentClient(
            baseURL: URL(string: "https://mac.example.com")!,
            credential: "test-secret",
            assistantID: UUID(),
            transport: transport
        )
        let opID = UUID()
        let payload = DiagnosticsUploadPayload(
            note: "一直未能完成转录以及无法取消转录",
            platform: "iOS",
            clientVersion: "0.8.54",
            clientBuild: "180",
            clientDiagnostics: ["tailnet_state": "Running", "audio_pending_count": "3"],
            clientLogs: ["ios-network-timing.json": "{\"schema\":3,\"routes\":[]}"]
        )

        let result = try await client.uploadDiagnostics(payload, operationID: opID)
        XCTAssertEqual(result.bundleID, "MOMO-7K4P-9X2M")
        XCTAssertEqual(result.includedSides, ["ios", "mac"])
        XCTAssertTrue(result.includesBothPhoneAndMac)

        let req = try XCTUnwrap(transport.capturedRequests.first)
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.path, "/momo/v1/diagnostics/upload")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Idempotency-Key"), opID.uuidString.lowercased())
        XCTAssertEqual(req.timeoutInterval, 60)

        let bodyData = try XCTUnwrap(req.httpBody)
        let bodyJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        let logs = try XCTUnwrap(bodyJSON["client_logs"] as? [String: String])
        XCTAssertEqual(logs["ios-network-timing.json"], "{\"schema\":3,\"routes\":[]}")
    }

    func testDualUploadExecutorPreReconnectsWhenNotReadyAndUploadsBothSides() async throws {
        struct Trace {
            var ready = false
            var events: [String] = []
            var seenIDs: [UUID] = []
        }
        let box = StateBox(Trace())
        let expected = makeDualResult()
        let opID = UUID()
        let payload = DiagnosticsUploadPayload(
            note: "转录卡住",
            platform: "iOS",
            clientDiagnostics: ["audio_pending_count": "2"],
            clientLogs: ["ios-network-timing.json": "{\"schema\":3}"]
        )

        let outcome = try await DualDiagnosticsUploadExecutor.execute(
            payload: payload,
            operationID: opID,
            isReady: { box.withLock { $0.ready } },
            reconnect: {
                box.withLock {
                    $0.events.append("reconnect")
                    $0.ready = true
                }
            },
            upload: { _, id in
                box.withLock {
                    $0.events.append("upload")
                    $0.seenIDs.append(id)
                }
                return expected
            }
        )

        XCTAssertEqual(outcome, .uploaded(expected))
        let trace = box.withLock { $0 }
        XCTAssertEqual(trace.events, ["reconnect", "upload"])
        XCTAssertEqual(trace.seenIDs, [opID])
    }

    func testDualUploadExecutorRetriesAfterConnectionLostAndInternalTransportCancellationWithSameKey() async throws {
        for transientError in [URLError(.networkConnectionLost) as Error, CancellationError() as Error] {
            struct Trace {
                var attempts = 0
                var reconnects = 0
                var seenIDs: [UUID] = []
            }
            let box = StateBox(Trace())
            let expected = makeDualResult(bundleID: "MOMO-2A3B-4C5D")
            let opID = UUID()
            let payload = DiagnosticsUploadPayload(
                note: "链路切换中断",
                platform: "iOS",
                clientLogs: ["ios-network-timing.json": "{\"schema\":3}"]
            )

            let outcome = try await DualDiagnosticsUploadExecutor.execute(
                payload: payload,
                operationID: opID,
                isReady: { true },
                reconnect: { box.withLock { $0.reconnects += 1 } },
                upload: { _, id in
                    let attempt = box.withLock { state -> Int in
                        state.attempts += 1
                        state.seenIDs.append(id)
                        return state.attempts
                    }
                    if attempt == 1 {
                        throw transientError
                    }
                    return expected
                }
            )

            XCTAssertEqual(outcome, .uploaded(expected))
            let trace = box.withLock { $0 }
            XCTAssertEqual(trace.reconnects, 1)
            XCTAssertEqual(trace.attempts, 2)
            XCTAssertEqual(trace.seenIDs, [opID, opID])
        }
    }

    func testDualUploadExecutorQueuesInsteadOfFakingPhoneOnlySuccessWhenMacRemainsUnreachable() async throws {
        struct Trace {
            var reconnects = 0
            var uploads = 0
        }
        let box = StateBox(Trace())
        let opID = UUID()
        let now = Date(timeIntervalSince1970: 1_766_000_000)
        let payload = DiagnosticsUploadPayload(
            note: "一直未能完成转录以及无法取消转录",
            platform: "iOS",
            clientDiagnostics: ["audio_pending_count": "4"],
            clientLogs: ["ios-network-timing.json": "{\"schema\":3}"]
        )

        let outcome = try await DualDiagnosticsUploadExecutor.execute(
            payload: payload,
            operationID: opID,
            now: now,
            isReady: { true },
            reconnect: { box.withLock { $0.reconnects += 1 } },
            upload: { _, _ in
                box.withLock { $0.uploads += 1 }
                throw URLError(.networkConnectionLost)
            }
        )

        guard case .queuedWaitingForMac(let pending) = outcome else {
            return XCTFail("Expected .queuedWaitingForMac, got \(outcome)")
        }
        XCTAssertEqual(pending.operationID, opID)
        XCTAssertEqual(pending.createdAt, now)
        XCTAssertEqual(pending.payload, payload)
        XCTAssertEqual(pending.attemptCount, 2)
        XCTAssertFalse(pending.lastFailureMessage.contains("NSURLErrorDomain"))
        XCTAssertFalse(pending.lastFailureMessage.contains("-1005"))
        XCTAssertTrue(pending.lastFailureMessage.contains("网络连接中断"))
        let trace = box.withLock { $0 }
        XCTAssertEqual(trace.reconnects, 1)
        XCTAssertEqual(trace.uploads, 2)
    }

    func testDualUploadExecutorPropagatesMacReachableGatewayErrorWithoutQueuing() async {
        let rateLimited = AgentClientError.http(
            status: 429,
            code: "rate_limited",
            message: "上传过于频繁，请稍后再试。",
            retryAfter: 300
        )
        let payload = DiagnosticsUploadPayload(note: "test", platform: "iOS")

        do {
            _ = try await DualDiagnosticsUploadExecutor.execute(
                payload: payload,
                isReady: { true },
                reconnect: { XCTFail("Should not reconnect when Mac returned 429") },
                upload: { _, _ in throw rateLimited }
            )
            XCTFail("Expected rateLimited error to propagate")
        } catch let error as AgentClientError {
            XCTAssertEqual(DiagnosticsUploadErrorFormatting.message(for: error), "上传过于频繁，请稍后再试。")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testPendingDiagnosticsUploadStorePersistsExpiresAndClears() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("momo-diag-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = PendingDiagnosticsUploadStore(directory: dir)
        let now = Date(timeIntervalSince1970: 1_766_000_000)
        let payload = DiagnosticsUploadPayload(
            note: "等待双端合并上传",
            platform: "iOS",
            clientDiagnostics: ["tailnet_state": "Running"],
            clientLogs: ["ios-network-timing.json": "{\"schema\":3}"]
        )
        let pending = PendingDiagnosticsUpload(
            operationID: UUID(),
            createdAt: now,
            payload: payload,
            lastFailureMessage: "与 Mac 的网络连接中断，未能完成双端上传。",
            attemptCount: 2
        )

        store.savePending(pending)
        XCTAssertEqual(store.loadPending(now: now.addingTimeInterval(60)), pending)
        // Expired after 24 hours
        XCTAssertNil(store.loadPending(now: now.addingTimeInterval(25 * 60 * 60)))

        let result = makeDualResult()
        store.saveLastCompleted(result)
        XCTAssertEqual(store.loadLastCompleted(), result)
        store.clearLastCompleted()
        XCTAssertNil(store.loadLastCompleted())
    }

    func testErrorFormattingAndMacUnavailableClassification() {
        let connLost = URLError(.networkConnectionLost)
        XCTAssertTrue(DiagnosticsUploadErrorFormatting.isMacUnavailableFailure(connLost))
        let formatted = DiagnosticsUploadErrorFormatting.message(for: connLost)
        XCTAssertFalse(formatted.contains("NSURLErrorDomain"))
        XCTAssertFalse(formatted.contains("-1005"))
        XCTAssertTrue(formatted.contains("网络连接中断"))

        let rateLimited = AgentClientError.http(
            status: 429,
            code: "rate_limited",
            message: "上传过于频繁，请稍后再试。",
            retryAfter: 300
        )
        XCTAssertFalse(DiagnosticsUploadErrorFormatting.isMacUnavailableFailure(rateLimited))
        XCTAssertEqual(DiagnosticsUploadErrorFormatting.message(for: rateLimited), "上传过于频繁，请稍后再试。")

        let remoteAccessOff = AgentClientError.http(
            status: 503,
            code: "access_denied",
            message: "Remote access is disabled",
            retryAfter: nil
        )
        XCTAssertTrue(DiagnosticsUploadErrorFormatting.isMacUnavailableFailure(remoteAccessOff))
        XCTAssertTrue(DiagnosticsUploadErrorFormatting.message(for: remoteAccessOff).contains("关闭远程访问"))

        let bareBadGateway = AgentClientError.http(status: 502, code: nil, message: nil, retryAfter: nil)
        XCTAssertTrue(DiagnosticsUploadErrorFormatting.isMacUnavailableFailure(bareBadGateway))
        let bareBadGatewayMsg = DiagnosticsUploadErrorFormatting.message(for: bareBadGateway)
        XCTAssertTrue(bareBadGatewayMsg.contains("502"))
        XCTAssertFalse(bareBadGatewayMsg.contains("Agent HTTP"))

        let bareGatewayTimeout = AgentClientError.http(status: 504, code: nil, message: nil, retryAfter: nil)
        XCTAssertTrue(DiagnosticsUploadErrorFormatting.isMacUnavailableFailure(bareGatewayTimeout))

        // Internal transport CancellationError (task not cancelled) is treated as link drop;
        // real task cancellation is not.
        XCTAssertTrue(DiagnosticsUploadErrorFormatting.isMacUnavailableFailure(CancellationError(), taskCancelled: false))
        XCTAssertFalse(DiagnosticsUploadErrorFormatting.isMacUnavailableFailure(CancellationError(), taskCancelled: true))
    }
}

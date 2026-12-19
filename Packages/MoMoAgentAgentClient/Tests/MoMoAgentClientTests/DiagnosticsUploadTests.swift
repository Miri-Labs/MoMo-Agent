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

    func testAccessServerAccessDeniedContractAndNoRawEnglishLeak() {
        // access_server.py catches ALL aiohttp.web.HTTPException and emits code="access_denied"
        // with e.reason for 401, 404, 413, and 503 alike. Only 503 means remote access is disabled.
        let revoked401 = AgentClientError.http(status: 401, code: "access_denied", message: "Unauthorized", retryAfter: nil)
        XCTAssertFalse(DiagnosticsUploadErrorFormatting.isMacUnavailableFailure(revoked401))
        XCTAssertTrue(DiagnosticsUploadErrorFormatting.isAuthenticationFailure(revoked401))
        let msg401 = DiagnosticsUploadErrorFormatting.message(for: revoked401)
        XCTAssertTrue(msg401.contains("身份校验"))
        XCTAssertFalse(msg401.contains("关闭远程访问"))
        XCTAssertFalse(msg401.contains("Unauthorized"))

        let oldMac404 = AgentClientError.http(status: 404, code: "access_denied", message: "Not Found", retryAfter: nil)
        XCTAssertFalse(DiagnosticsUploadErrorFormatting.isMacUnavailableFailure(oldMac404))
        let msg404 = DiagnosticsUploadErrorFormatting.message(for: oldMac404)
        XCTAssertTrue(msg404.contains("更新 Mac"))
        XCTAssertFalse(msg404.contains("关闭远程访问"))
        XCTAssertFalse(msg404.contains("Not Found"))

        let tooLarge413 = AgentClientError.http(status: 413, code: "access_denied", message: "Request Entity Too Large", retryAfter: nil)
        XCTAssertFalse(DiagnosticsUploadErrorFormatting.isMacUnavailableFailure(tooLarge413))
        let msg413 = DiagnosticsUploadErrorFormatting.message(for: tooLarge413)
        XCTAssertTrue(msg413.contains("过大"))
        XCTAssertFalse(msg413.contains("关闭远程访问"))
        XCTAssertFalse(msg413.contains("Request Entity Too Large"))

        let legacyTooLarge400 = AgentClientError.http(status: 400, code: "invalid_request", message: "Payload too large", retryAfter: nil)
        XCTAssertFalse(DiagnosticsUploadErrorFormatting.isMacUnavailableFailure(legacyTooLarge400))
        let msgLegacy400 = DiagnosticsUploadErrorFormatting.message(for: legacyTooLarge400)
        XCTAssertTrue(msgLegacy400.contains("过大"))
        XCTAssertFalse(msgLegacy400.contains("Payload too large"))

        let english502 = AgentClientError.http(status: 502, code: "unavailable", message: "Bad Gateway", retryAfter: nil)
        XCTAssertTrue(DiagnosticsUploadErrorFormatting.isMacUnavailableFailure(english502))
        let msg502 = DiagnosticsUploadErrorFormatting.message(for: english502)
        XCTAssertTrue(msg502.contains("502"))
        XCTAssertFalse(msg502.contains("Bad Gateway"))
    }

    func testTransientTransportErrorRespectsNonTransientCases() async {
        // Non-transient RelayError cases must fail fast without retrying or 24h queuing.
        XCTAssertFalse(DiagnosticsUploadErrorFormatting.isMacUnavailableFailure(RelayError.authentication))
        XCTAssertTrue(DiagnosticsUploadErrorFormatting.isAuthenticationFailure(RelayError.authentication))
        XCTAssertFalse(DiagnosticsUploadErrorFormatting.isMacUnavailableFailure(RelayError.requestTooLarge))
        XCTAssertFalse(DiagnosticsUploadErrorFormatting.isMacUnavailableFailure(RelayError.invalidConfiguration))

        // Transient RelayError cases still classify as Mac unavailable.
        XCTAssertTrue(DiagnosticsUploadErrorFormatting.isMacUnavailableFailure(RelayError.unavailable))
        XCTAssertTrue(DiagnosticsUploadErrorFormatting.isMacUnavailableFailure(RelayError.protocolFailure))

        let payload = DiagnosticsUploadPayload(note: "auth fail", platform: "iOS")
        for permanentError in [RelayError.authentication, RelayError.requestTooLarge, RelayError.invalidConfiguration] {
            do {
                _ = try await DualDiagnosticsUploadExecutor.execute(
                    payload: payload,
                    isReady: { true },
                    reconnect: { XCTFail("Must not reconnect for permanent RelayError \(permanentError)") },
                    upload: { _, _ in throw permanentError }
                )
                XCTFail("Expected \(permanentError) to throw without queuing")
            } catch let thrown as RelayError {
                XCTAssertEqual(thrown, permanentError)
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }
    }

    @MainActor
    func testCoordinatorBackgroundFlushSucceedsWhenForegroundIdleAndRespectsBudget() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("momo-diag-bg-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = PendingDiagnosticsUploadStore(directory: dir)
        let foregroundReady = false
        let backgroundPermitted = true
        let budgetBox = StateBox(false)
        let uploadedIDs = StateBox<[UUID]>([])
        let expected = makeDualResult(bundleID: "MOMO-BG01-OK99")

        let coordinator = DualDiagnosticsUploadCoordinator(
            store: store,
            dependencies: .init(
                canContactServer: { true },
                isAuthenticationRequired: { false },
                permitsForegroundTransfers: { foregroundReady },
                permitsBackgroundDelivery: { backgroundPermitted },
                hasBackgroundBudget: { _ in budgetBox.withLock { $0 } },
                reconnect: {},
                upload: { _, opID in
                    uploadedIDs.withLock { $0.append(opID) }
                    return expected
                },
                persistSynchronously: true
            )
        )

        let opID = UUID()
        let outcome = try await coordinator.submit(
            payload: DiagnosticsUploadPayload(note: "offline", platform: "iOS"),
            operationID: opID
        )
        guard case .queuedWaitingForMac = outcome else {
            return XCTFail("Expected queued outcome while offline")
        }
        XCTAssertTrue(coordinator.hasPendingUpload)

        // Foreground flush must no-op while backgrounded (.idle -> permitsForegroundTransfers == false).
        await coordinator.flushPendingIfNeeded(allowBackgroundDelivery: false)
        XCTAssertTrue(uploadedIDs.withLock { $0.isEmpty })
        XCTAssertTrue(coordinator.hasPendingUpload)

        // Background flush with insufficient budget must skip cleanly without mutating attemptCount.
        let attemptsBeforeBudgetSkip = coordinator.pendingUpload?.attemptCount
        await coordinator.flushPendingIfNeeded(allowBackgroundDelivery: true)
        XCTAssertTrue(uploadedIDs.withLock { $0.isEmpty })
        XCTAssertEqual(coordinator.pendingUpload?.attemptCount, attemptsBeforeBudgetSkip)

        // Background flush with budget & permitsBackgroundDelivery succeeds even though foreground is .idle.
        budgetBox.withLock { $0 = true }
        await coordinator.flushPendingIfNeeded(allowBackgroundDelivery: true)
        XCTAssertEqual(uploadedIDs.withLock { $0 }, [opID])
        XCTAssertNil(coordinator.pendingUpload)
        XCTAssertEqual(coordinator.lastCompletedUpload, expected)
    }

    @MainActor
    func testCoordinatorPreventsReconnectAutoFlushRaceOnExplicitSubmitAndRetry() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("momo-diag-race-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = PendingDiagnosticsUploadStore(directory: dir)
        var foregroundReady = false
        var uploadedIDs: [UUID] = []
        weak var weakCoordinator: DualDiagnosticsUploadCoordinator?

        let coordinator = DualDiagnosticsUploadCoordinator(
            store: store,
            dependencies: .init(
                canContactServer: { true },
                isAuthenticationRequired: { false },
                permitsForegroundTransfers: { foregroundReady },
                permitsBackgroundDelivery: { true },
                reconnect: {
                    foregroundReady = true
                    // Mirror PhoneRemoteAgent.reconnect() -> onRestored() / refreshConnectedContent()
                    await weakCoordinator?.flushPendingIfNeeded(allowBackgroundDelivery: false)
                },
                upload: { _, opID in
                    uploadedIDs.append(opID)
                    return DiagnosticsUploadResult(
                        ok: true,
                        bundleID: "MOMO-\(opID.uuidString.prefix(8))",
                        uploadedAt: "2026-12-19T00:00:00Z",
                        expiresAt: "2027-01-02T00:00:00Z",
                        sizeBytes: 1000,
                        sha256: "abc",
                        includedFiles: ["summary.json"],
                        gateway: "https://diag.momoagent.im",
                        includedSides: ["ios", "mac"]
                    )
                },
                persistSynchronously: true
            )
        )
        weakCoordinator = coordinator

        // 1. Seed a stale pending upload (OLD_ID).
        let oldID = UUID()
        store.savePending(PendingDiagnosticsUpload(
            operationID: oldID,
            payload: DiagnosticsUploadPayload(note: "old", platform: "iOS"),
            lastFailureMessage: "断联"
        ))
        // Re-create coordinator from disk to load OLD_ID.
        let reloaded = DualDiagnosticsUploadCoordinator(
            store: store,
            dependencies: .init(
                canContactServer: { true },
                isAuthenticationRequired: { false },
                permitsForegroundTransfers: { foregroundReady },
                permitsBackgroundDelivery: { true },
                reconnect: {
                    foregroundReady = true
                    await weakCoordinator?.flushPendingIfNeeded(allowBackgroundDelivery: false)
                },
                upload: { _, opID in
                    uploadedIDs.append(opID)
                    return DiagnosticsUploadResult(
                        ok: true,
                        bundleID: "MOMO-\(opID.uuidString.prefix(8))",
                        uploadedAt: "2026-12-19T00:00:00Z",
                        expiresAt: "2027-01-02T00:00:00Z",
                        sizeBytes: 1000,
                        sha256: "abc",
                        includedFiles: ["summary.json"],
                        gateway: "https://diag.momoagent.im",
                        includedSides: ["ios", "mac"]
                    )
                },
                persistSynchronously: true
            )
        )
        weakCoordinator = reloaded
        XCTAssertEqual(reloaded.pendingUpload?.operationID, oldID)

        // Explicit new submit while not ready must supersede OLD_ID before reconnect()
        // and block reconnect-triggered auto-flush from sending a duplicate POST.
        let newID = UUID()
        let newOutcome = try await reloaded.submit(
            payload: DiagnosticsUploadPayload(note: "fresh", platform: "iOS"),
            operationID: newID
        )
        guard case .uploaded(let newResult) = newOutcome else {
            return XCTFail("Expected .uploaded for new submit")
        }
        XCTAssertEqual(uploadedIDs, [newID])
        XCTAssertEqual(reloaded.lastCompletedUpload, newResult)
        XCTAssertNil(reloaded.pendingUpload)

        // 2. Manual retry while not ready must also block reconnect-triggered auto-flush.
        uploadedIDs.removeAll()
        foregroundReady = false
        let retryID = UUID()
        let queuedAgain = try await reloaded.submit(
            payload: DiagnosticsUploadPayload(note: "retry-target", platform: "iOS"),
            operationID: retryID
        )
        // Re-seed pending directly since reconnect sets foregroundReady = true above.
        _ = queuedAgain
        uploadedIDs.removeAll()
        foregroundReady = false
        store.savePending(PendingDiagnosticsUpload(
            operationID: retryID,
            payload: DiagnosticsUploadPayload(note: "retry-target", platform: "iOS"),
            lastFailureMessage: "断联"
        ))
        let retryCoordinator = DualDiagnosticsUploadCoordinator(
            store: store,
            dependencies: .init(
                canContactServer: { true },
                isAuthenticationRequired: { false },
                permitsForegroundTransfers: { foregroundReady },
                permitsBackgroundDelivery: { true },
                reconnect: {
                    foregroundReady = true
                    await weakCoordinator?.flushPendingIfNeeded(allowBackgroundDelivery: false)
                },
                upload: { _, opID in
                    uploadedIDs.append(opID)
                    return DiagnosticsUploadResult(
                        ok: true,
                        bundleID: "MOMO-RETRY-OK",
                        uploadedAt: "2026-12-19T00:00:00Z",
                        expiresAt: "2027-01-02T00:00:00Z",
                        sizeBytes: 1000,
                        sha256: "abc",
                        includedFiles: ["summary.json"],
                        gateway: "https://diag.momoagent.im",
                        includedSides: ["ios", "mac"]
                    )
                },
                persistSynchronously: true
            )
        )
        weakCoordinator = retryCoordinator
        let retryOutcome = try await retryCoordinator.retryPending()
        guard case .uploaded(let retryResult) = retryOutcome else {
            return XCTFail("Expected .uploaded for manual retry")
        }
        XCTAssertEqual(retryResult.bundleID, "MOMO-RETRY-OK")
        XCTAssertEqual(uploadedIDs, [retryID])
        XCTAssertNil(retryCoordinator.pendingUpload)
    }

    @MainActor
    func testCoordinatorAutoFlushHandlesCancellation401AndPermanentErrorsWithoutLooping() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("momo-diag-errors-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = PendingDiagnosticsUploadStore(directory: dir)

        // 1. Real task cancellation during auto-flush preserves pending state without incrementing attempts.
        let cancelOpID = UUID()
        store.savePending(PendingDiagnosticsUpload(
            operationID: cancelOpID,
            payload: DiagnosticsUploadPayload(note: "bg", platform: "iOS"),
            lastFailureMessage: "初始失败",
            attemptCount: 2
        ))
        let cancelCoordinator = DualDiagnosticsUploadCoordinator(
            store: store,
            dependencies: .init(
                canContactServer: { true },
                isAuthenticationRequired: { false },
                permitsForegroundTransfers: { false },
                permitsBackgroundDelivery: { true },
                reconnect: {},
                upload: { _, _ in
                    try await Task.sleep(for: .seconds(5))
                    return self.makeDualResult()
                },
                persistSynchronously: true
            )
        )
        let flushTask = Task { @MainActor in
            await cancelCoordinator.flushPendingIfNeeded(allowBackgroundDelivery: true)
        }
        try await Task.sleep(for: .milliseconds(30))
        flushTask.cancel()
        await flushTask.value
        XCTAssertEqual(cancelCoordinator.pendingUpload?.operationID, cancelOpID)
        XCTAssertEqual(cancelCoordinator.pendingUpload?.attemptCount, 2)
        XCTAssertEqual(cancelCoordinator.pendingUpload?.lastFailureMessage, "初始失败")

        // 2. 401 during auto-flush calls onAuthenticationFailure and clears pending queue.
        var authFailures: [Error] = []
        let authCoordinator = DualDiagnosticsUploadCoordinator(
            store: store,
            dependencies: .init(
                canContactServer: { true },
                isAuthenticationRequired: { false },
                permitsForegroundTransfers: { false },
                permitsBackgroundDelivery: { true },
                reconnect: {},
                upload: { _, _ in
                    throw AgentClientError.http(status: 401, code: "access_denied", message: "Unauthorized", retryAfter: nil)
                },
                onAuthenticationFailure: { authFailures.append($0) },
                persistSynchronously: true
            )
        )
        await authCoordinator.flushPendingIfNeeded(allowBackgroundDelivery: true)
        XCTAssertEqual(authFailures.count, 1)
        XCTAssertNil(authCoordinator.pendingUpload)

        // 3. Permanent / rate-limited HTTP errors (400/404/413/429) stop background looping.
        for status in [400, 404, 413, 429] {
            store.savePending(PendingDiagnosticsUpload(
                operationID: UUID(),
                payload: DiagnosticsUploadPayload(note: "perm-\(status)", platform: "iOS"),
                lastFailureMessage: "断联"
            ))
            let permCoordinator = DualDiagnosticsUploadCoordinator(
                store: store,
                dependencies: .init(
                    canContactServer: { true },
                    isAuthenticationRequired: { false },
                    permitsForegroundTransfers: { false },
                    permitsBackgroundDelivery: { true },
                    reconnect: {},
                    upload: { _, _ in
                        throw AgentClientError.http(status: status, code: nil, message: nil, retryAfter: nil)
                    },
                    persistSynchronously: true
                )
            )
            await permCoordinator.flushPendingIfNeeded(allowBackgroundDelivery: true)
            XCTAssertNil(permCoordinator.pendingUpload, "Expected status \(status) to clear pending queue")
        }

        // 4. Manual retry hitting 429 clears the orange waiting card and propagates 429.
        store.savePending(PendingDiagnosticsUpload(
            operationID: UUID(),
            payload: DiagnosticsUploadPayload(note: "manual-429", platform: "iOS"),
            lastFailureMessage: "断联"
        ))
        let retry429Coordinator = DualDiagnosticsUploadCoordinator(
            store: store,
            dependencies: .init(
                canContactServer: { true },
                isAuthenticationRequired: { false },
                permitsForegroundTransfers: { true },
                permitsBackgroundDelivery: { true },
                reconnect: {},
                upload: { _, _ in
                    throw AgentClientError.http(status: 429, code: "rate_limited", message: "上传过于频繁，请稍后再试。", retryAfter: 60)
                },
                persistSynchronously: true
            )
        )
        do {
            _ = try await retry429Coordinator.retryPending()
            XCTFail("Expected 429 to propagate")
        } catch AgentClientError.http(429, _, _, _) {
            XCTAssertNil(retry429Coordinator.pendingUpload)
        }

        // 5. .authenticationRequired state fails fast with 401 without queuing an offline card.
        let authRequiredCoordinator = DualDiagnosticsUploadCoordinator(
            store: store,
            dependencies: .init(
                canContactServer: { false },
                isAuthenticationRequired: { true },
                permitsForegroundTransfers: { false },
                permitsBackgroundDelivery: { false },
                reconnect: { XCTFail("Should not reconnect when authentication is already required") },
                upload: { _, _ in XCTFail("Should not upload"); return self.makeDualResult() },
                persistSynchronously: true
            )
        )
        do {
            _ = try await authRequiredCoordinator.submit(payload: DiagnosticsUploadPayload(note: "expired", platform: "iOS"))
            XCTFail("Expected 401 when authentication is required")
        } catch AgentClientError.http(401, _, _, _) {
            XCTAssertNil(authRequiredCoordinator.pendingUpload)
        }
    }
}

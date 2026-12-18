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

    private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
        struct RecordedRequest: Sendable {
            let method: String?
            let url: URL?
            let headers: [String: String]
            let body: Data
        }

        private static let lock = NSLock()
        nonisolated(unsafe) private static var handler: ((URLRequest, Data) -> Result<(Int, Data), Error>)?
        nonisolated(unsafe) private static var recorded: [RecordedRequest] = []

        static func reset(handler: @escaping (URLRequest, Data) -> Result<(Int, Data), Error>) {
            lock.withLock {
                self.handler = handler
                self.recorded = []
            }
        }

        static func snapshot() -> [RecordedRequest] {
            lock.withLock { recorded }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            var body = request.httpBody ?? Data()
            if body.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buf, maxLength: buf.count)
                    if count <= 0 { break }
                    body.append(buf, count: count)
                }
            }
            let currentHandler = Self.lock.withLock { () -> ((URLRequest, Data) -> Result<(Int, Data), Error>)? in
                Self.recorded.append(RecordedRequest(
                    method: request.httpMethod,
                    url: request.url,
                    headers: request.allHTTPHeaderFields ?? [:],
                    body: body
                ))
                return Self.handler
            }
            guard let currentHandler else {
                client?.urlProtocol(self, didFailWithError: URLError(.unknown))
                return
            }
            switch currentHandler(request, body) {
            case .success(let (status, data)):
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: status,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            case .failure(let error):
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    func testUploadDiagnosticsAttachesIdempotencyKeyAndSixtySecondTimeout() async throws {
        let json = """
        {
          "ok": true,
          "bundle_id": "MOMO-7K4P-9X2M",
          "uploaded_at": "2026-12-18T13:20:00Z",
          "expires_at": "2027-01-01T13:20:00Z",
          "size_bytes": 12345,
          "sha256": "deadbeef",
          "included_files": ["summary.json", "logs/desktop-momo_agent.log"],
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
            clientDiagnostics: ["tailnet_state": "Running"]
        )

        let result = try await client.uploadDiagnostics(payload, operationID: opID)
        XCTAssertEqual(result.bundleID, "MOMO-7K4P-9X2M")
        XCTAssertNil(result.partialNotice)

        let req = try XCTUnwrap(transport.capturedRequests.first)
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.path, "/momo/v1/diagnostics/upload")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Idempotency-Key"), opID.uuidString.lowercased())
        XCTAssertEqual(req.timeoutInterval, 60)
    }

    func testMinimalZipArchiveMatchesStandardCRC32AndZipSignatures() {
        // IEEE 802.3 CRC-32 standard check vector: "123456789" -> 0xCBF43926
        XCTAssertEqual(MinimalZipArchive.crc32(Data("123456789".utf8)), 0xCBF43926)

        let zip = MinimalZipArchive.encode(entries: [
            ("summary.json", Data("{\"ok\":true}\n".utf8)),
            ("logs/network-timing.json", Data("{\"schema\":3}\n".utf8)),
        ])
        XCTAssertGreaterThanOrEqual(zip.count, 22)
        // Starts with PK\x03\x04 (local file header)
        XCTAssertEqual([zip[0], zip[1], zip[2], zip[3]], [0x50, 0x4b, 0x03, 0x04])
        // Ends with PK\x05\x06 (EOCD, 22 bytes with 0-byte comment)
        let eocdOffset = zip.count - 22
        XCTAssertEqual(
            [zip[eocdOffset], zip[eocdOffset + 1], zip[eocdOffset + 2], zip[eocdOffset + 3]],
            [0x50, 0x4b, 0x05, 0x06]
        )
        XCTAssertNotNil(zip.range(of: Data("summary.json".utf8)))
        XCTAssertNotNil(zip.range(of: Data("logs/network-timing.json".utf8)))
    }

    func testDirectDiagnosticsUploaderRetriesNetworkLossAndUploadsValidZip() async throws {
        let attemptsLock = NSLock()
        var attempts = 0
        StubURLProtocol.reset { _, _ in
            let current = attemptsLock.withLock { () -> Int in
                attempts += 1
                return attempts
            }
            if current == 1 {
                return .failure(URLError(.networkConnectionLost))
            }
            let body = """
            {
              "id": "MOMO-2A3B-4C5D",
              "created_at": "2026-12-18T13:30:00Z",
              "expires_at": "2027-01-01T13:30:00Z",
              "size_bytes": 512,
              "sha256": "abc123"
            }
            """
            return .success((201, Data(body.utf8)))
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]

        let payload = DiagnosticsUploadPayload(
            note: "一直未能完成转录以及无法取消转录",
            platform: "iOS",
            clientVersion: "0.8.54",
            clientBuild: "180",
            clientDiagnostics: ["connection_state": "offline", "tailnet_state": "Running"]
        )
        let timing = Data("{\"schema\":3,\"routes\":[]}".utf8)

        let result = try await DirectDiagnosticsUploader.upload(
            payload: payload,
            networkTimingJSON: timing,
            macFailure: URLError(.networkConnectionLost),
            gatewayURL: URL(string: "http://127.0.0.1:8787")!,
            configuration: config
        )

        XCTAssertEqual(result.bundleID, "MOMO-2A3B-4C5D")
        XCTAssertEqual(result.includedFiles, ["summary.json", "logs/network-timing.json"])
        XCTAssertNotNil(result.partialNotice)

        let recorded = StubURLProtocol.snapshot()
        XCTAssertEqual(recorded.count, 2)
        let last = try XCTUnwrap(recorded.last)
        XCTAssertEqual(last.method, "POST")
        XCTAssertEqual(last.url?.path, "/v1/bundles")
        XCTAssertEqual(last.headers["Content-Type"], "application/zip")
        XCTAssertEqual(last.headers["X-MoMo-Platform"], "iOS-direct")
        XCTAssertEqual(last.headers["X-MoMo-Note"]?.removingPercentEncoding, "一直未能完成转录以及无法取消转录")
        XCTAssertEqual([last.body[0], last.body[1], last.body[2], last.body[3]], [0x50, 0x4b, 0x03, 0x04])
        XCTAssertNotNil(last.body.range(of: Data("NSURLErrorDomain".utf8)))
        XCTAssertNotNil(last.body.range(of: Data("-1005".utf8)))
    }

    func testDirectDiagnosticsUploaderRejectsNonLoopbackHTTPGateway() async {
        do {
            _ = try DirectDiagnosticsUploader.validateGatewayURL(URL(string: "http://diag.example.com")!)
            XCTFail("Expected invalidEndpoint for non-loopback HTTP URL")
        } catch AgentClientError.invalidEndpoint {
            // Expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testErrorFormattingAndFallbackEligibility() {
        let connLost = URLError(.networkConnectionLost)
        XCTAssertTrue(DiagnosticsUploadErrorFormatting.shouldFallbackToDirectUpload(after: connLost))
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
        XCTAssertFalse(DiagnosticsUploadErrorFormatting.shouldFallbackToDirectUpload(after: rateLimited))
        XCTAssertEqual(DiagnosticsUploadErrorFormatting.message(for: rateLimited), "上传过于频繁，请稍后再试。")

        let macOffline = AgentClientError.http(
            status: 503,
            code: "unavailable",
            message: "Mac Agent 暂时不可用",
            retryAfter: nil
        )
        XCTAssertTrue(DiagnosticsUploadErrorFormatting.shouldFallbackToDirectUpload(after: macOffline))
        XCTAssertFalse(DiagnosticsUploadErrorFormatting.shouldFallbackToDirectUpload(after: CancellationError()))
    }
}

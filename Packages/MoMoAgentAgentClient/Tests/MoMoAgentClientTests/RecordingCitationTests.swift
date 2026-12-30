import Foundation
import XCTest
@testable import MoMoAgentClient

final class RecordingCitationTests: XCTestCase, @unchecked Sendable {
    private let session = "00000000-0000-0000-0000-000000000010"
    private let span = "00000000-0000-0000-0000-000000000011"
    private var url: URL { URL(string: "momoagent://source/\(session)/\(span)?version=78&generation=0")! }
    private var sourceID: String { "00000000-0000-0000-0000-000000000012/" + session }
    private var revision: String { "0:86:abc:0" }
    private func source(_ revision: String? = nil, id: String? = nil) -> [String: Any] {
        ["id": id ?? sourceID, "revision": revision ?? self.revision, "total_characters": 8000]
    }
    private func textPage(_ spans: [[String: Any]], offset: Int = 0, next: Int? = nil, revision: String? = nil) -> [String: Any] {
        var result: [String: Any] = ["source_revision": revision ?? self.revision, "text": "测试原文", "offset": offset,
                                    "end": next ?? 8000, "total_characters": 8000, "spans": spans]
        if let next { result["next_offset"] = next }
        return result
    }
    private func client(_ replies: [[String: Any]]) throws -> (AgentClient, CitationTransport) {
        let transport = CitationTransport(try replies.map { try JSONSerialization.data(withJSONObject: $0) })
        return (try AgentClient(baseURL: URL(string: "http://127.0.0.1:8766")!, credential: "test-only",
                                assistantID: UUID(), transport: transport), transport)
    }
    private var target: [String: Any] { ["id": span, "text": "对应的录音原文", "recorded_at": 1000] }

    func testURLRejectsMalformedIdentityAndUnsafeVariants() {
        XCTAssertNotNil(RecordingCitation(url: url))
        for value in [url.absoluteString + "&version=1", url.absoluteString + "#other",
                      url.absoluteString.replacingOccurrences(of: "version=78", with: "version=+78"),
                      url.absoluteString.replacingOccurrences(of: "version=78", with: "version=9223372036854775808"),
                      url.absoluteString.replacingOccurrences(of: "source/", with: "user@source/"),
                      url.absoluteString.replacingOccurrences(of: "source/", with: "source:80/"),
                      url.absoluteString.replacingOccurrences(of: "generation=0", with: "generation=-1") ] {
            XCTAssertNil(RecordingCitation(url: URL(string: value)!), value)
        }
    }
    func testFindsOlderCitationAcrossBothSourceAndTextPagesAndMarksCurrentText() async throws {
        let (client, transport) = try client([
            ["items": [], "next_cursor": "second"], ["items": [source()]],
            textPage([], next: 4000), textPage([target], offset: 4000)
        ])
        let result = try await client.recordingCitation(RecordingCitation(url: url)!)
        XCTAssertEqual(result.span.text, "对应的录音原文")
        XCTAssertTrue(result.showsUpdatedTranscript)
        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.url!.path }, ["/v1/sources", "/v1/sources", "/v1/source", "/v1/source"])
        XCTAssertTrue(requests[3].url!.query!.contains("offset=4000"))
    }
    func testSameVersionDoesNotClaimAnUpdate() async throws {
        let rev = "0:78:abc:0"
        let (client, _) = try client([["items": [source(rev)]], textPage([target], revision: rev)])
        let result = try await client.recordingCitation(RecordingCitation(url: url)!)
        XCTAssertFalse(result.showsUpdatedTranscript)
    }
    func testDesktopSelectionCarriesExactRecordingAndSpan() async throws {
        let (client, _) = try client([["items": [source()]], textPage([target])])
        let result = try await client.recordingCitation(RecordingCitation(url: url)!)
        let attachment = try result.source.recordingAttachment(spans: [result.span], title: "引用")
        let reference = try XCTUnwrap(attachment.recording)
        XCTAssertEqual(reference.libraryID.uuidString.lowercased(), String(sourceID.split(separator: "/")[0]))
        XCTAssertEqual(reference.sessions.first?.spanIDs, [UUID(uuidString: span)!])
        XCTAssertEqual(reference.sessions.first?.version, 86)
        XCTAssertEqual(reference.sessions.first?.generation, 0)
    }

    func testMissingDeletedOrAmbiguousSourcesNeverSelectAnotherRecording() async throws {
        for sources in [[], [source(), source(id: "00000000-0000-0000-0000-000000000013/" + session)]] {
            let (client, _) = try client([["items": sources]])
            do { _ = try await client.recordingCitation(RecordingCitation(url: url)!); XCTFail("Must reject missing/ambiguous source") }
            catch is RecordingCitationError { }
        }
    }
    func testChangedGenerationFutureVersionAndMissingSpanFailClosed() async throws {
        for revision in ["1:86:abc:0", "0:77:abc:0", "0:86:abc:1", "invalid"] {
            let (client, transport) = try client([["items": [source(revision)]]])
            do { _ = try await client.recordingCitation(RecordingCitation(url: url)!); XCTFail("Must reject changed identity") }
            catch is RecordingCitationError { }
            let requests = await transport.requests
            XCTAssertEqual(requests.count, 1)
        }
        let (client, _) = try client([["items": [source()]], textPage([])])
        do { _ = try await client.recordingCitation(RecordingCitation(url: url)!); XCTFail("Must reject missing span") }
        catch is RecordingCitationError { }
    }
    func testRevisionChangesAndStuckPaginationDoNotReadUnrelatedTextOrLoop() async throws {
        for replies in [
            [["items": [source()]], textPage([target], revision: "0:87:def:0")],
            [["items": [source()]], textPage([], next: 0)],
            [["items": [], "next_cursor": "same"], ["items": [], "next_cursor": "same"]]
        ] {
            let (client, _) = try client(replies)
            do { _ = try await client.recordingCitation(RecordingCitation(url: url)!); XCTFail("Must reject inconsistent pages") }
            catch is RecordingCitationError { }
        }
    }

    func testSourceDeltaEncodesQueryAndDecodesWirePayload() async throws {
        let deletedID = "00000000-0000-0000-0000-000000000099"
        let (client, transport) = try client([[
            "source_id": sourceID,
            "source_revision": revision,
            "generation": 1,
            "version": 86,
            "after_seq": 42,
            "next_seq": 44,
            "has_more": true,
            "reset_required": false,
            "spans": [target],
            "deleted_span_ids": [deletedID],
        ]])
        let page = try await client.sourceDelta(sourceID: sourceID, afterSeq: 42, generation: 1, limit: 200)
        XCTAssertEqual(page.sourceId, sourceID)
        XCTAssertEqual(page.sourceRevision, revision)
        XCTAssertEqual(page.generation, 1)
        XCTAssertEqual(page.version, 86)
        XCTAssertEqual(page.afterSeq, 42)
        XCTAssertEqual(page.nextSeq, 44)
        XCTAssertTrue(page.hasMore)
        XCTAssertFalse(page.resetRequired)
        XCTAssertEqual(page.spans.map(\.id), [span])
        XCTAssertEqual(page.deletedSpanIds, [deletedID])

        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        let reqURL = try XCTUnwrap(requests[0].url)
        XCTAssertEqual(reqURL.path, "/v1/source/delta")
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: reqURL, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["source_id"], sourceID)
        XCTAssertEqual(items["after_seq"], "42")
        XCTAssertEqual(items["generation"], "1")
        XCTAssertEqual(items["limit"], "200")
    }

    private func decodeSource(_ dict: [String: Any]) throws -> ContextSource {
        let data = try JSONSerialization.data(withJSONObject: dict)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(ContextSource.self, from: data)
    }

    private func decodeTextPage(_ dict: [String: Any]) throws -> SourceTextPage {
        let data = try JSONSerialization.data(withJSONObject: dict)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(SourceTextPage.self, from: data)
    }

    func testReadTranscriptPagesAutoRefreshesAndRetriesOn409MidPagination() async throws {
        let rev1 = "0:1:aaa:0"
        let rev2 = "0:2:bbb:0"
        let win1: [String: Any] = [
            "id": "\(sourceID)#w0", "source_id": sourceID, "source_revision": rev1,
            "recorded_at": 1000.0, "end_at": 1060.0, "offset": 0, "end": 10, "total_characters": 10
        ]
        let win2: [String: Any] = [
            "id": "\(sourceID)#w0", "source_id": sourceID, "source_revision": rev2,
            "recorded_at": 1000.0, "end_at": 1120.0, "offset": 0, "end": 14, "total_characters": 14
        ]
        let s1 = try decodeSource(["id": sourceID, "revision": rev1, "total_characters": 10, "windows": [win1]])
        let s2 = try decodeSource(["id": sourceID, "revision": rev2, "total_characters": 14, "windows": [win2]])
        let p1Rev1 = try decodeTextPage([
            "source_revision": rev1, "text": "旧页一", "offset": 0, "end": 5, "total_characters": 10, "next_offset": 5,
            "spans": [["id": "sp-old", "text": "旧页一", "recorded_at": 1000.0]]
        ])
        let p1Rev2 = try decodeTextPage([
            "source_revision": rev2, "text": "新页一", "offset": 0, "end": 7, "total_characters": 14, "next_offset": 7,
            "spans": [["id": "sp-new-1", "text": "新页一", "recorded_at": 1000.0]]
        ])
        let p2Rev2 = try decodeTextPage([
            "source_revision": rev2, "text": "新页二", "offset": 7, "end": 14, "total_characters": 14,
            "spans": [["id": "sp-new-2", "text": "新页二", "recorded_at": 1070.0]]
        ])

        var refreshCount = 0
        var requestedRevisions: [(String, Int)] = []
        var committedRevisions: [String] = []

        let result = try await ContextSource.readTranscriptPages(
            source: s1,
            window: s1.windows?.first,
            pageSize: 7,
            retryBackoff: .zero,
            fetchLatestSource: {
                refreshCount += 1
                return s2
            },
            fetchPage: { src, offset, _ in
                requestedRevisions.append((src.revision, offset))
                if src.revision == rev1 && offset == 0 { return p1Rev1 }
                if src.revision == rev1 && offset == 5 {
                    throw AgentClientError.http(status: 409, code: "revision_conflict", message: "Source changed")
                }
                if src.revision == rev2 && offset == 0 { return p1Rev2 }
                if src.revision == rev2 && offset == 7 { return p2Rev2 }
                XCTFail("Unexpected request: \(src.revision) @ \(offset)")
                throw URLError(.badServerResponse)
            },
            onCommit: { snapshot, _ in
                committedRevisions.append(snapshot.source.revision)
            }
        )

        XCTAssertEqual(refreshCount, 1)
        XCTAssertEqual(result.source.revision, rev2)
        XCTAssertEqual(result.window?.end, 14)
        XCTAssertEqual(result.text, "新页一\n新页二")
        XCTAssertEqual(result.spans.map(\.id), ["sp-new-1", "sp-new-2"], "Must discard partial rev1 spans on 409 restart")
        XCTAssertEqual(requestedRevisions.map { "\($0.0)@\($0.1)" }, ["\(rev1)@0", "\(rev1)@5", "\(rev2)@0", "\(rev2)@7"])
        XCTAssertEqual(committedRevisions, [rev1, rev2, rev2])
    }

    func testReadTranscriptPagesBounds409RetriesWithoutInfiniteLoop() async throws {
        let s1 = try decodeSource(["id": sourceID, "revision": "0:1:a:0", "total_characters": 100])
        var version = 1
        var fetchLatestCalls = 0
        var fetchPageCalls = 0

        do {
            _ = try await ContextSource.readTranscriptPages(
                source: s1,
                maxConflictRetries: 3,
                retryBackoff: .zero,
                fetchLatestSource: {
                    fetchLatestCalls += 1
                    version += 1
                    return try self.decodeSource(["id": self.sourceID, "revision": "0:\(version):x:0", "total_characters": 100])
                },
                fetchPage: { _, _, _ in
                    fetchPageCalls += 1
                    throw AgentClientError.http(status: 409, code: "revision_conflict", message: "still changing")
                }
            )
            XCTFail("Must surface 409 once maxConflictRetries is exhausted")
        } catch AgentClientError.http(409, "revision_conflict", _, _) {
            XCTAssertEqual(fetchLatestCalls, 3)
            XCTAssertEqual(fetchPageCalls, 4)
        }
    }

    func testReadTranscriptPagesRefreshRevisionFirstFetchesLatestBeforeReading() async throws {
        let s1 = try decodeSource(["id": sourceID, "revision": "0:1:stale:0", "total_characters": 50])
        let s2 = try decodeSource(["id": sourceID, "revision": "0:2:fresh:0", "total_characters": 80])
        let freshPage = try decodeTextPage([
            "source_revision": "0:2:fresh:0", "text": "最新全文", "offset": 0, "end": 80, "total_characters": 80,
            "spans": [["id": "sp-fresh", "text": "最新全文", "recorded_at": 1000.0]]
        ])

        var events: [String] = []
        let result = try await ContextSource.readTranscriptPages(
            source: s1,
            refreshRevisionFirst: true,
            retryBackoff: .zero,
            fetchLatestSource: {
                events.append("refresh")
                return s2
            },
            fetchPage: { src, offset, _ in
                events.append("read:\(src.revision)@\(offset)")
                XCTAssertEqual(src.revision, "0:2:fresh:0", "Retry button must never read with the stale revision first")
                return freshPage
            }
        )

        XCTAssertEqual(events, ["refresh", "read:0:2:fresh:0@0"])
        XCTAssertEqual(result.source.revision, "0:2:fresh:0")
        XCTAssertEqual(result.text, "最新全文")
    }

    func testReadTranscriptPagesFailsCleanlyOnDeletedSourceAndNon409Errors() async throws {
        let s1 = try decodeSource(["id": sourceID, "revision": "0:1:a:0", "total_characters": 50])

        // Deleted source on refreshRevisionFirst throws unavailable without calling fetchPage.
        var pageCalls = 0
        do {
            _ = try await ContextSource.readTranscriptPages(
                source: s1,
                refreshRevisionFirst: true,
                retryBackoff: .zero,
                fetchLatestSource: { nil },
                fetchPage: { _, _, _ in
                    pageCalls += 1
                    throw URLError(.badServerResponse)
                }
            )
            XCTFail("Expected unavailable error")
        } catch RecordingCitationError.unavailable {
            XCTAssertEqual(pageCalls, 0)
        }

        // Non-409 HTTP error propagates immediately without calling fetchLatestSource.
        var refreshCalls = 0
        do {
            _ = try await ContextSource.readTranscriptPages(
                source: s1,
                retryBackoff: .zero,
                fetchLatestSource: {
                    refreshCalls += 1
                    return s1
                },
                fetchPage: { _, _, _ in
                    throw AgentClientError.http(status: 500, code: "storage_failure", message: "boom")
                }
            )
            XCTFail("Expected 500 error")
        } catch AgentClientError.http(500, "storage_failure", _, _) {
            XCTAssertEqual(refreshCalls, 0)
        }
    }

    func testResolvedWindowAndReadBoundsHandleWindowShiftAndClamping() throws {
        let oldWin = ContextSourceWindow(
            id: "\(sourceID)#old", sourceId: sourceID, sourceRevision: "0:1:a:0",
            recordedAt: 2000, endAt: 2100, offset: 50, end: 500, totalCharacters: 500, summary: nil, preview: nil
        )
        let shifted = try decodeSource([
            "id": sourceID, "revision": "0:2:b:0", "total_characters": 300,
            "windows": [[
                "id": "\(sourceID)#resegmented", "source_id": sourceID, "source_revision": "0:2:b:0",
                "recorded_at": 1990.0, "end_at": 2200.0, "offset": 20, "end": 280, "total_characters": 300
            ]]
        ])
        let matched = shifted.resolvedWindow(matching: oldWin)
        XCTAssertEqual(matched.id, "\(sourceID)#resegmented")
        let bounds = shifted.readBounds(for: matched)
        XCTAssertEqual(bounds.start, 20)
        XCTAssertEqual(bounds.end, 280)

        let shrunk = try decodeSource(["id": sourceID, "revision": "0:3:c:0", "total_characters": 100])
        let clamped = shrunk.readBounds(for: oldWin)
        XCTAssertEqual(clamped.start, 50)
        XCTAssertEqual(clamped.end, 100)

        // Leading-edge shift (first few seconds trimmed) falls back to max interval overlap.
        let trimmedLead = try decodeSource([
            "id": sourceID, "revision": "0:4:d:0", "total_characters": 300,
            "windows": [[
                "id": "\(sourceID)#trimmed", "source_id": sourceID, "source_revision": "0:4:d:0",
                "recorded_at": 2005.0, "end_at": 2150.0, "offset": 10, "end": 250, "total_characters": 300
            ]]
        ])
        XCTAssertEqual(trimmedLead.resolvedWindow(matching: oldWin).id, "\(sourceID)#trimmed")
    }

    func testReadTranscriptPagesContinuation409RestartsAndEmptyTranscriptCompletes() async throws {
        let rev1 = "0:1:aaa:0"
        let rev2 = "0:2:bbb:0"
        let s1 = try decodeSource(["id": sourceID, "revision": rev1, "total_characters": 20])
        let s2 = try decodeSource(["id": sourceID, "revision": rev2, "total_characters": 12])
        let existingPage = try decodeTextPage([
            "source_revision": rev1, "text": "旧前缀", "offset": 0, "end": 10, "total_characters": 20, "next_offset": 10,
            "spans": [["id": "sp-stale", "text": "旧前缀", "recorded_at": 1000.0]]
        ])
        let freshPage = try decodeTextPage([
            "source_revision": rev2, "text": "全新全文", "offset": 0, "end": 12, "total_characters": 12,
            "spans": [["id": "sp-new", "text": "全新全文", "recorded_at": 1000.0]]
        ])

        var offsets: [Int] = []
        let continued = try await ContextSource.readTranscriptPages(
            source: s1,
            existingPage: existingPage,
            existingText: "旧前缀",
            existingSpans: existingPage.spans ?? [],
            retryBackoff: .zero,
            fetchLatestSource: { s2 },
            fetchPage: { src, offset, _ in
                offsets.append(offset)
                if src.revision == rev1 {
                    throw AgentClientError.http(status: 409, code: "revision_conflict", message: "stale")
                }
                return freshPage
            }
        )
        XCTAssertEqual(offsets, [10, 0], "Continuation 409 must restart from offset 0 on latest revision")
        XCTAssertEqual(continued.text, "全新全文")
        XCTAssertEqual(continued.spans.map(\.id), ["sp-new"])

        // Mismatched existingPage revision vs active source revision must restart from offset 0 without stale offset.
        var mismatchedOffsets: [Int] = []
        let restarted = try await ContextSource.readTranscriptPages(
            source: s2,
            existingPage: existingPage,
            existingText: "旧前缀",
            existingSpans: existingPage.spans ?? [],
            retryBackoff: .zero,
            fetchLatestSource: { s2 },
            fetchPage: { _, offset, _ in
                mismatchedOffsets.append(offset)
                return freshPage
            }
        )
        XCTAssertEqual(mismatchedOffsets, [0])
        XCTAssertEqual(restarted.text, "全新全文")

        // Empty transcript (totalCharacters == 0) reads once and finishes cleanly.
        let emptySource = try decodeSource(["id": sourceID, "revision": "0:1:empty:0", "total_characters": 0])
        let emptyPage = try decodeTextPage([
            "source_revision": "0:1:empty:0", "text": "", "offset": 0, "end": 0, "total_characters": 0, "spans": []
        ])
        var emptyReads = 0
        let emptyResult = try await ContextSource.readTranscriptPages(
            source: emptySource,
            retryBackoff: .zero,
            fetchLatestSource: { emptySource },
            fetchPage: { _, offset, limit in
                emptyReads += 1
                XCTAssertEqual(offset, 0)
                XCTAssertEqual(limit, 1)
                return emptyPage
            }
        )
        XCTAssertEqual(emptyReads, 1)
        XCTAssertEqual(emptyResult.text, "")
        XCTAssertTrue(emptyResult.spans.isEmpty)
    }
}

private actor CitationTransport: AgentTransport {
    nonisolated let requiresExclusiveRouting = true
    private var replies: [Data]
    private(set) var requests: [URLRequest] = []
    init(_ replies: [Data]) { self.replies = replies }
    func open(_ request: URLRequest) async throws -> AgentByteStream? {
        requests.append(request)
        guard !replies.isEmpty else { throw URLError(.badServerResponse) }
        let data = replies.removeFirst()
        return AgentByteStream(status: 200, contentType: "application/json", chunks: AsyncThrowingStream { continuation in
            continuation.yield(data); continuation.finish()
        })
    }
}

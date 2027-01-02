import Foundation
import CryptoKit

public struct SourceEnvelope: Codable, Sendable, Equatable {
    public struct PendingTranscriptionRange: Codable, Sendable, Equatable {
        public let start, end: Double
        public init(start: Double, end: Double) { self.start = start; self.end = end }
    }
    public struct Span: Codable, Sendable, Equatable {
        public let id, text: String, recordedAt: Double, isOwner: Bool?, timezoneOffset: Int?, endAt: Double?
        public init(id: UUID, text: String, recordedAt: Date, isOwner: Bool? = nil, timezoneOffset: Int? = nil, endAt: Date? = nil) {
            self.id = id.uuidString.lowercased(); self.text = text; self.recordedAt = recordedAt.timeIntervalSince1970
            self.isOwner = isOwner; self.timezoneOffset = timezoneOffset; self.endAt = endAt?.timeIntervalSince1970
        }
    }
    public let libraryId, sessionId, deviceId: String, generation, version: Int64, deleted: Bool, recordedAt: Double
    public let spans: [Span], textSha256: String
    public var pendingTranscriptionRanges: [PendingTranscriptionRange]?
    public var sourceID: String { libraryId + "/" + sessionId }

    public init(library: UUID, session: UUID, device: UUID, generation: Int64, version: Int64,
                deleted: Bool = false, recordedAt: Date, spans: [Span], pendingTranscriptionRanges: [PendingTranscriptionRange]? = nil) {
        libraryId = library.uuidString.lowercased(); sessionId = session.uuidString.lowercased()
        deviceId = device.uuidString.lowercased(); self.generation = generation; self.version = version
        self.deleted = deleted; self.recordedAt = recordedAt.timeIntervalSince1970; self.spans = spans
        textSha256 = SHA256.hash(data: Data(spans.map(\.text).joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
        self.pendingTranscriptionRanges = pendingTranscriptionRanges
    }

    public func tombstone() -> SourceEnvelope {
        SourceEnvelope(library: UUID(uuidString: libraryId)!, session: UUID(uuidString: sessionId)!,
                       device: UUID(uuidString: deviceId)!, generation: generation + 1, version: 0, deleted: true,
                       recordedAt: Date(timeIntervalSince1970: recordedAt), spans: [], pendingTranscriptionRanges: [])
    }
}

public struct SourceReceipt: Codable, Sendable { public let sourceId, sourceRevision: String; public let revision: Int64 }
public struct SpeakerRelabelInstruction: Codable, Sendable, Identifiable, Equatable {
    public let id, sourceId, sessionId: String, spanIds: [String], newSpeaker: String, isOwner: Bool, scope, reason: String
}
public struct SpeakerExclusionInstruction: Codable, Sendable {
    public let id, speaker: String, sessionId: String?, spanIds: [String], recordedFrom: Double?
}
public struct DreamTriggerReceipt: Codable, Sendable { public let jobId, state: String; public let enqueued: Bool }
public struct ContextStatus: Codable, Sendable {
    public let workspaceId: UUID, revision: Int64?, memoriesWatermark: String?
    public var memoryGraphWatermark: String? = nil
    public let sourcesWatermark: String?
    public var summariesWatermark: String? = nil
    public let sourceSync: Bool, memoryWriter: String, memoryPending, memoryNeedsReview: Int?
    public let memoryReview: MemoryReviewStatus?, speakerRelabels: [SpeakerRelabelInstruction]?
    public let speakerExclusions: [SpeakerExclusionInstruction]?, retireUnknownSpeaker: Bool?
}
public struct MemoryReviewStatus: Codable, Sendable, Equatable {
    public struct Dream: Codable, Sendable, Equatable { public let at: Double }
    public let enabled, running: Bool
    public var providerBlocked: Bool? = nil
    public let lastUpdated: Double?, pending, needsReview: Int, dream: Dream?
}
public struct ContextMemory: Codable, Sendable, Identifiable, Equatable {
    public struct Evidence: Codable, Sendable, Equatable {
        public let sourceId, sourceRevision, quote: String, recordedAt: Double?
    }
    public let id, text, kind, basis, status: String, revision: Int64, evidence: [Evidence]
    public var path: String? = nil
}
public struct MemoryPage: Codable, Sendable {
    public let baseRevision: Int64?, removedIds: [String]?, workspaceId: UUID?, revision: Int64, items: [ContextMemory], nextCursor: String?
}
public struct ForgetMemory: Codable, Sendable {
    public let id: String, operationId: UUID, baseRevision: Int64
    public init(memory: ContextMemory) { id = memory.id; operationId = UUID(); baseRevision = memory.revision }
}
public struct ContextEventChapter: Codable, Sendable, Equatable, Hashable {
    public let at: Double, title: String
    public init(at: Double, title: String) { self.at = at; self.title = title }
}
public struct ContextEventWindow: Codable, Sendable, Equatable {
    public let startAt, endAt: Double, firstSpanId, lastSpanId: String, timezoneOffset: Int, scene: String?, chapters: [ContextEventChapter]?
    public init(startAt: Double, endAt: Double, firstSpanId: String, lastSpanId: String, timezoneOffset: Int,
                scene: String? = nil, chapters: [ContextEventChapter]? = nil) {
        self.startAt = startAt; self.endAt = endAt; self.firstSpanId = firstSpanId; self.lastSpanId = lastSpanId
        self.timezoneOffset = timezoneOffset; self.scene = scene; self.chapters = chapters
    }
}
public struct ContextSourceWindow: Decodable, Sendable, Identifiable, Equatable {
    public let id, sourceId, sourceRevision: String, recordedAt, endAt: Double?, offset, end, totalCharacters: Int
    public let summary, summaryIcon, preview, naturalDay: String?, timezoneOffset: Int?, dateEvidence, scene: String?, chapters: [ContextEventChapter]?
    public init(id: String, sourceId: String, sourceRevision: String, recordedAt: Double?, endAt: Double?,
                offset: Int, end: Int, totalCharacters: Int, summary: String?, summaryIcon: String? = nil, preview: String?,
                naturalDay: String? = nil, timezoneOffset: Int? = nil, dateEvidence: String? = nil,
                scene: String? = nil, chapters: [ContextEventChapter]? = nil) {
        self.id = id; self.sourceId = sourceId; self.sourceRevision = sourceRevision; self.recordedAt = recordedAt
        self.endAt = endAt; self.offset = offset; self.end = end; self.totalCharacters = totalCharacters
        self.summary = summary; self.summaryIcon = summaryIcon; self.preview = preview; self.naturalDay = naturalDay
        self.timezoneOffset = timezoneOffset; self.dateEvidence = dateEvidence; self.scene = scene; self.chapters = chapters
    }
}
public struct ContextSource: Decodable, Sendable, Identifiable, Equatable {
    public struct Organization: Decodable, Sendable, Equatable { public let state: String, error: String? }
    public let id, revision: String, eventsHash: String?, recordedAt: Double?, totalCharacters: Int
    public let summary, summaryIcon, preview: String?, organization: Organization?, windows: [ContextSourceWindow]?
}
public struct SourcePage: Decodable, Sendable { public let items: [ContextSource], nextCursor: String? }
public struct RecordingSearchMatch: Decodable, Identifiable, Sendable {
    public let sourceId, sourceRevision, spanId: String, sourceOffset, sourceEnd: Int, text: String, recordedAt: Double?, speaker: String?
    public var id: String { sourceId + "/" + spanId }
    public var citationURL: URL? {
        let ids = sourceId.split(separator: "/"), rev = sourceRevision.split(separator: ":")
        guard ids.count == 2, rev.count == 4, rev[3] == "0",
              let session = UUID(uuidString: String(ids[1])), let span = UUID(uuidString: spanId),
              let version = Int64(rev[1]), let generation = Int64(rev[0]) else { return nil }
        return URL(string: "momoagent://source/\(session)/\(span)?version=\(version)&generation=\(generation)")
    }
}
public struct SourceTextSpan: Codable, Sendable, Identifiable, Equatable {
    public let timezoneOffset: Int?, endAt: Double?, id: String, recordedAt: Double?, text, citationUrl, speaker: String?
    public let isOwner: Bool?, clusterKey, voiceProfileId: String?

    public func replacingSpeaker(_ speaker: String?, isOwner: Bool?, voiceProfileId: String?) -> SourceTextSpan {
        let updatedText: String? = text.map { rawText in
            var body = rawText
            if let prev = self.speaker?.trimmingCharacters(in: .whitespacesAndNewlines), !prev.isEmpty {
                let prefixWithSpace = "[\(prev)] "
                let prefixExact = "[\(prev)]"
                if body.hasPrefix(prefixWithSpace) {
                    body = String(body.dropFirst(prefixWithSpace.count))
                } else if body.hasPrefix(prefixExact) {
                    body = String(body.dropFirst(prefixExact.count)).trimmingCharacters(in: .whitespaces)
                }
            }
            if let next = speaker?.trimmingCharacters(in: .whitespacesAndNewlines), !next.isEmpty {
                return body.isEmpty ? "[\(next)]" : "[\(next)] \(body)"
            }
            return body
        }
        return SourceTextSpan(
            timezoneOffset: timezoneOffset,
            endAt: endAt,
            id: id,
            recordedAt: recordedAt,
            text: updatedText,
            citationUrl: citationUrl,
            speaker: speaker,
            isOwner: isOwner,
            clusterKey: clusterKey,
            voiceProfileId: voiceProfileId
        )
    }
}
public struct SourceTextPage: Decodable, Sendable {
    public let sourceRevision, text: String, offset, end, totalCharacters: Int, nextOffset: Int?
    public let spans: [SourceTextSpan]?, eventWindows: [ContextEventWindow]?, eventsHash: String?, earlyHour: Int?
}
public struct SourceTranscriptReadResult: Sendable {
    public let source: ContextSource
    public let window: ContextSourceWindow?
    public let text: String
    public let spans: [SourceTextSpan]
    public let page: SourceTextPage?
}

extension ContextSource {
    public func resolvedWindow(matching target: ContextSourceWindow) -> ContextSourceWindow {
        guard let windows, !windows.isEmpty else { return target }
        if let exact = windows.first(where: { $0.id == target.id }) {
            return exact
        }
        if let targetStart = target.recordedAt {
            if let matched = windows.first(where: {
                guard let start = $0.recordedAt else { return false }
                let end = max(start, $0.endAt ?? start)
                return abs(start - targetStart) <= 1.0 || (start <= targetStart && targetStart <= end)
            }) {
                return matched
            }
            let targetEnd = max(targetStart, target.endAt ?? targetStart)
            if targetEnd > targetStart,
               let best = windows.compactMap({ candidate -> (ContextSourceWindow, Double)? in
                   guard let start = candidate.recordedAt else { return nil }
                   let overlap = min(max(start, candidate.endAt ?? start), targetEnd) - max(start, targetStart)
                   return overlap > 0 ? (candidate, overlap) : nil
               }).max(by: { $0.1 < $1.1 })?.0 {
                return best
            }
        }
        return target
    }

    public func readBounds(for window: ContextSourceWindow?) -> (start: Int, end: Int) {
        let clampedTotal = max(0, totalCharacters)
        let end = min(max(0, window?.end ?? clampedTotal), clampedTotal)
        let start = min(max(0, window?.offset ?? 0), end)
        return (start, end)
    }

    /// Reads paginated transcript pages with automatic 409 `revision_conflict` recovery.
    /// When `refreshRevisionFirst` is true, fetches the latest source metadata before the first page read.
    /// Bounds conflict retries by `maxConflictRetries` to prevent infinite retry loops.
    public static func readTranscriptPages(
        isolation: isolated (any Actor)? = #isolation,
        source: ContextSource,
        window: ContextSourceWindow? = nil,
        existingPage: SourceTextPage? = nil,
        existingText: String = "",
        existingSpans: [SourceTextSpan] = [],
        refreshRevisionFirst: Bool = false,
        maxConflictRetries: Int = 3,
        pageSize: Int = 16_000,
        retryBackoff: Duration = .milliseconds(150),
        fetchLatestSource: () async throws -> ContextSource?,
        fetchPage: (ContextSource, Int, Int) async throws -> SourceTextPage,
        onCommit: (SourceTranscriptReadResult, Bool) -> Void = { _, _ in }
    ) async throws -> SourceTranscriptReadResult {
        var activeSource = source
        var activeWindow = window.map { activeSource.resolvedWindow(matching: $0) }
        var conflictRetries = 0
        let retryLimit = max(0, maxConflictRetries)
        let effectivePageSize = max(1, pageSize)

        func refreshLatest() async throws -> ContextSource {
            guard let latest = try await fetchLatestSource() else {
                throw RecordingCitationError.unavailable
            }
            try Task.checkCancellation()
            activeSource = latest
            activeWindow = window.map { latest.resolvedWindow(matching: $0) }
            return latest
        }

        if refreshRevisionFirst {
            _ = try await refreshLatest()
        }

        var restartFromBeginning = existingPage == nil || refreshRevisionFirst || existingPage?.sourceRevision != activeSource.revision

        while true {
            let bounds = activeSource.readBounds(for: activeWindow)
            var nextPage = restartFromBeginning ? nil : existingPage
            var nextText = restartFromBeginning ? "" : existingText
            var nextSpans = restartFromBeginning ? [] : existingSpans
            var seenSpanIDs = Set(nextSpans.map(\.id))
            var pagesFetched = 0

            do {
                while nextPage == nil || (nextPage?.nextOffset.map { $0 < bounds.end } ?? false) {
                    let currentOffset = nextPage?.nextOffset ?? bounds.start
                    let pageLimit = min(effectivePageSize, max(1, bounds.end - currentOffset))
                    let next = try await fetchPage(activeSource, currentOffset, pageLimit)
                    try Task.checkCancellation()
                    guard next.end > currentOffset || next.nextOffset == nil else {
                        throw URLError(.cannotParseResponse)
                    }
                    if !nextText.isEmpty && !next.text.isEmpty && !nextText.hasSuffix("\n") {
                        nextText += "\n"
                    }
                    nextText += next.text
                    if let incomingSpans = next.spans {
                        for span in incomingSpans where seenSpanIDs.insert(span.id).inserted {
                            nextSpans.append(span)
                        }
                    }
                    nextPage = next
                    pagesFetched += 1
                    let isLastPage = !(next.nextOffset.map { $0 < bounds.end } ?? false)
                    if pagesFetched == 1 || isLastPage {
                        onCommit(
                            SourceTranscriptReadResult(
                                source: activeSource,
                                window: activeWindow,
                                text: nextText,
                                spans: nextSpans,
                                page: next
                            ),
                            isLastPage
                        )
                    }
                }
                return SourceTranscriptReadResult(
                    source: activeSource,
                    window: activeWindow,
                    text: nextText,
                    spans: nextSpans,
                    page: nextPage
                )
            } catch AgentClientError.http(409, "revision_conflict", _, _) where conflictRetries < retryLimit {
                conflictRetries += 1
                let previousRevision = activeSource.revision
                let latest = try await refreshLatest()
                restartFromBeginning = true
                if latest.revision == previousRevision && retryBackoff > .zero {
                    try await Task.sleep(for: retryBackoff)
                }
            }
        }
    }
}
public struct SourceDeltaPage: Decodable, Sendable {
    public let sourceId, sourceRevision: String, generation, version, afterSeq, nextSeq: Int64
    public let hasMore, resetRequired: Bool, spans: [SourceTextSpan], deletedSpanIds: [String]
}

extension AgentClient {
    public func contextStatus() async throws -> ContextStatus { try await decode(ContextStatus.self, path: ["v1", "status"], snakeCase: true) }
    public func syncSource(_ source: SourceEnvelope) async throws -> SourceReceipt { try await post(SourceReceipt.self, path: ["v1", "sources"], payload: source, snakeCase: true) }

    public func memories(after: String? = nil, revision: Int64? = nil, sinceRevision: Int64? = nil, limit: Int = 100) async throws -> MemoryPage {
        var q = [URLQueryItem(name: "limit", value: String(limit))]
        if let after { q.append(.init(name: "after", value: after)) }
        if let revision { q.append(.init(name: "revision", value: String(revision))) }
        if let sinceRevision { q.append(.init(name: "since_revision", value: String(sinceRevision))) }
        return try await decode(MemoryPage.self, path: ["v1", "memories"], query: q, snakeCase: true)
    }

    public func memoryGraph(sinceWatermark: String? = nil, forceRefresh: Bool = false) async throws -> MemoryGraphResponse {
        var q: [URLQueryItem] = []
        if let sinceWatermark, !sinceWatermark.isEmpty { q.append(.init(name: "since_watermark", value: sinceWatermark)) }
        if forceRefresh { q.append(.init(name: "refresh", value: "1")) }
        return try await decode(MemoryGraphResponse.self, path: ["v1", "memories", "graph"], query: q, snakeCase: true)
    }

    /// A nil item list means the cached revision is still current. Older Macs return a full page.
    public func notebookChanges(workspace: UUID, cached: [ContextMemory], since revision: Int64?, pageSize: Int) async throws -> (items: [ContextMemory]?, revision: Int64) {
        var base = revision, verifiedLegacy = false
        for attempt in 0..<4 {
            var items: [ContextMemory] = [], removed = Set<String>(), cursor: String?, seen = Set<String>(), readingRev: Int64?, isDelta = false
            do {
                repeat {
                    try Task.checkCancellation()
                    let page = try await memories(after: cursor, revision: readingRev, sinceRevision: base, limit: pageSize)
                    if let id = page.workspaceId { guard id == workspace else { throw AgentClientError.invalidResponse } }
                    else if !verifiedLegacy {
                        let st = try await contextStatus()
                        guard st.workspaceId == workspace, st.sourceSync, st.memoryWriter == "SuperAgent" else { throw AgentClientError.invalidResponse }
                        verifiedLegacy = true
                    }
                    if let readingRev, readingRev != page.revision { throw AgentClientError.invalidResponse }
                    if cursor != nil && isDelta != (page.baseRevision != nil) { base = nil; throw AgentClientError.http(status: 409, code: "revision_conflict", message: nil) }
                    guard page.baseRevision == nil || page.baseRevision == base else { throw AgentClientError.invalidResponse }
                    isDelta = page.baseRevision != nil; readingRev = page.revision
                    items += page.items; removed.formUnion(page.removedIds ?? []); cursor = page.nextCursor
                    if let cursor, !seen.insert(cursor).inserted { throw AgentClientError.invalidResponse }
                } while cursor != nil
                guard let current = readingRev else { throw AgentClientError.invalidResponse }
                if isDelta {
                    if current == base && items.isEmpty && removed.isEmpty { return (nil, current) }
                    removed.formUnion(items.map(\.id))
                    items = (items + cached.filter { !removed.contains($0.id) }).sorted { $0.id < $1.id }
                }
                return (items, current)
            } catch AgentClientError.http(409, "revision_conflict", _, _) where attempt < 3 {
                try await Task.sleep(for: .milliseconds(150))
            }
        }
        throw AgentClientError.invalidResponse
    }

    public func forget(_ mutation: ForgetMemory) async throws {
        _ = try await request(path: ["v1", "memories", "forget"], method: "POST", body: try Self.snakeEncoder().encode(mutation))
    }

    public func triggerDream() async throws -> DreamTriggerReceipt {
        try await decode(DreamTriggerReceipt.self, path: ["v1", "memories", "dream"], method: "POST", body: Data("{}".utf8), snakeCase: true)
    }

    public func acknowledgeSpeakerRelabels(ids: [String]) async throws {
        _ = try await request(path: ["v1", "speakers", "ack"], method: "POST", body: try Self.snakeEncoder().encode(["ids": ids]))
    }

    public func readSearchMatch(_ hit: RecordingSearchMatch) async throws -> String {
        let q = [URLQueryItem(name: "source_id", value: hit.sourceId), .init(name: "revision", value: hit.sourceRevision),
                 .init(name: "offset", value: String(hit.sourceOffset)), .init(name: "limit", value: "1")]
        let page = try await decode(SourceTextPage.self, path: ["v1", "source"], query: q, snakeCase: true)
        guard page.sourceRevision == hit.sourceRevision, let text = page.spans?.first(where: { $0.id == hit.spanId })?.text else { throw RecordingCitationError.changed }
        return text
    }

    public func searchRecordings(_ query: String) async throws -> [RecordingSearchMatch] {
        struct Results: Decodable { let matches: [RecordingSearchMatch] }
        return try await decode(Results.self, path: ["v1", "recordings", "search"], method: "POST",
                                body: try JSONEncoder().encode(["query": query]), snakeCase: true).matches
    }

    public func sources(after: String? = nil, summarize: Bool = false, limit: Int? = nil, metadataOnly: Bool = false,
                        order: String? = nil, timeout: TimeInterval? = nil) async throws -> SourcePage {
        var q: [URLQueryItem] = []
        if let limit { q.append(.init(name: "limit", value: String(limit))) }
        if let after { q.append(.init(name: "after", value: after)) }
        if summarize { q.append(.init(name: "summarize", value: "1")) }
        if metadataOnly { q.append(.init(name: "metadata_only", value: "1")) }
        if let order, !order.isEmpty { q.append(.init(name: "order", value: order)) }
        return try await decode(SourcePage.self, path: ["v1", "sources"], query: q, timeout: timeout, snakeCase: true)
    }

    public func sourceText(_ source: ContextSource, offset: Int = 0, limit: Int? = nil, compact: Bool = false,
                           eventsOnly: Bool = false, timeout: TimeInterval? = nil) async throws -> SourceTextPage {
        var q = [URLQueryItem(name: "source_id", value: source.id), .init(name: "revision", value: source.revision), .init(name: "offset", value: String(offset))]
        if let limit { q.append(.init(name: "limit", value: String(limit))) }
        if compact { q.append(.init(name: "compact", value: "1")) }
        if eventsOnly { q.append(.init(name: "events_only", value: "1")) }
        return try await decode(SourceTextPage.self, path: ["v1", "source"], query: q, timeout: timeout, snakeCase: true)
    }

    public func sourceDelta(sourceID: String, afterSeq: Int64 = 0, generation: Int64? = nil, limit: Int? = nil,
                            timeout: TimeInterval? = nil) async throws -> SourceDeltaPage {
        var q = [URLQueryItem(name: "source_id", value: sourceID), .init(name: "after_seq", value: String(max(0, afterSeq)))]
        if let generation { q.append(.init(name: "generation", value: String(generation))) }
        if let limit { q.append(.init(name: "limit", value: String(limit))) }
        return try await decode(SourceDeltaPage.self, path: ["v1", "source", "delta"], query: q, timeout: timeout, snakeCase: true)
    }
}

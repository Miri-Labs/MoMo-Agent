import Foundation
import Observation
import MoMoAgentClient
import MoMoArchive
import MoMoContracts

/// A phone outbox/cache only. Accepted jobs run to completion on Mac without a phone connection.
@MainActor @Observable
final class PhoneRecordingSummaries {
    private(set) var failure: String?
    @ObservationIgnored var onChanged: (() -> Void)?
    @ObservationIgnored var onAuthenticationRequired: ((Error) -> Void)?
    @ObservationIgnored var onLinkFailure: ((Error) -> Void)?
    @ObservationIgnored var shouldDeferBulkBackfill: (@MainActor () -> Bool)?
    @ObservationIgnored private let archive: ArchiveStore
    @ObservationIgnored private let client: AgentClient
    @ObservationIgnored private let file: URL
    @ObservationIgnored private let expectedLibraryID: UUID
    @ObservationIgnored private let expectedConnection: AgentConnection
    @ObservationIgnored private let diskWriter = SummaryDiskWriter()
    @ObservationIgnored private var persistGeneration: UInt64 = 0
    private var saved: State
    @ObservationIgnored private var hydrated = true
    @ObservationIgnored private var hydrateTask: Task<Void, Error>?
    @ObservationIgnored private var hydrationError: Error?
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var inFlight: Task<Void, Never>?
    @ObservationIgnored private var completedSyncTask: Task<Void, Never>?
    @ObservationIgnored private var completedSyncFollowUp: (quickBackground: Bool, remoteWatermark: String?)?
    @ObservationIgnored private var lastCompletedSyncAt: Date?
    @ObservationIgnored private var lastBulkBackfillAttemptAt: Date?
    @ObservationIgnored private var lastBulkBackfillHadMore = false
    @ObservationIgnored private var completedFeedUnsupported = false
    @ObservationIgnored private var active = false
    @ObservationIgnored private var lastValidatedToken: ArchiveStore.TimelineRevisionToken?
    @ObservationIgnored private var lastValidatedRevisions: Set<String> = []
    @ObservationIgnored private var idlePollStreak = 0
    @ObservationIgnored private var pollAfter: [String: Date] = [:]
    @ObservationIgnored private var lastHoldRead: [String: Date] = [:]
    nonisolated private static let terminalStates: Set<String> = ["done", "needs_review", "superseded"]

    var lastSyncedWatermark: String? { saved.completedWatermark }
    var hasCompletedCursor: Bool { saved.completedCursor != nil }

    func resetCompletedFeedAvailability() {
        completedFeedUnsupported = false
        lastBulkBackfillAttemptAt = nil
        lastBulkBackfillHadMore = false
    }

    nonisolated private static func isTerminal(_ state: String?) -> Bool {
        guard let state else { return false }
        return terminalStates.contains(state)
    }

    private struct Item: Codable, Sendable {
        let windowID: TimelineWindowID
        var window: TimelineWindow?
        var receipt: RemoteSummaryReceipt?
        var userRequested: Bool
        let strippedLegacyWindow: Bool

        init(window: TimelineWindow, receipt: RemoteSummaryReceipt? = nil) {
            self.windowID = window.id
            self.window = PhoneRecordingSummaries.isTerminal(receipt?.state) ? nil : window
            self.receipt = receipt
            self.userRequested = true
            self.strippedLegacyWindow = false
        }

        private enum CodingKeys: String, CodingKey {
            case windowID, window, receipt, userRequested
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let decodedReceipt = try container.decodeIfPresent(RemoteSummaryReceipt.self, forKey: .receipt)
            let decodedWindow = try container.decodeIfPresent(TimelineWindow.self, forKey: .window)
            if let explicitID = try container.decodeIfPresent(TimelineWindowID.self, forKey: .windowID) {
                self.windowID = explicitID
            } else if let decodedWindow {
                self.windowID = decodedWindow.id
            } else {
                throw DecodingError.keyNotFound(
                    CodingKeys.windowID,
                    DecodingError.Context(codingPath: container.codingPath, debugDescription: "Missing windowID and window")
                )
            }
            self.userRequested = try container.decodeIfPresent(Bool.self, forKey: .userRequested) ?? false
            self.receipt = decodedReceipt
            let terminal = PhoneRecordingSummaries.isTerminal(decodedReceipt?.state)
            self.window = terminal ? nil : decodedWindow
            self.strippedLegacyWindow = terminal && decodedWindow != nil
        }
    }
    private struct CachedFingerprintSummary: Codable, Sendable, Equatable {
        let id: String
        let text: String
        let finished: TimeInterval?

        init(id: String, text: String, finished: TimeInterval? = nil) {
            self.id = id
            self.text = text
            self.finished = finished
        }
    }

    private struct CachedEventSummary: Codable, Sendable, Equatable {
        let id: String
        let text: String
        let finished: TimeInterval?
        let windowEndAt: TimeInterval?
        let firstSpanID: String?
    }

    private struct State: Codable, Sendable {
        static let currentCompletedFeedVersion = 2

        let libraryID: UUID
        let connection: AgentConnection
        var items: [String: Item] = [:]
        var byFingerprint: [String: CachedFingerprintSummary] = [:]
        var byEvent: [String: CachedEventSummary] = [:]
        var byWindow: [String: CachedEventSummary] = [:]
        var completedCursor: String? = nil
        var completedWatermark: String? = nil
        var completedFeedVersion: Int = State.currentCompletedFeedVersion

        init(libraryID: UUID, connection: AgentConnection) {
            self.libraryID = libraryID
            self.connection = connection
        }

        private enum CodingKeys: String, CodingKey {
            case libraryID, connection, items, byFingerprint, byEvent, byWindow, completedCursor, completedWatermark, completedFeedVersion
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            libraryID = try container.decode(UUID.self, forKey: .libraryID)
            connection = try container.decode(AgentConnection.self, forKey: .connection)
            items = try container.decodeIfPresent([String: Item].self, forKey: .items) ?? [:]
            byFingerprint = try container.decodeIfPresent([String: CachedFingerprintSummary].self, forKey: .byFingerprint) ?? [:]
            byEvent = try container.decodeIfPresent([String: CachedEventSummary].self, forKey: .byEvent) ?? [:]
            byWindow = try container.decodeIfPresent([String: CachedEventSummary].self, forKey: .byWindow) ?? [:]
            let feedVersion = try container.decodeIfPresent(Int.self, forKey: .completedFeedVersion) ?? 1
            if feedVersion < Self.currentCompletedFeedVersion {
                // One-time cursor reset on upgrade so existing historical summaries re-populate
                // `byEvent` / `byWindow` metadata without re-running any Mac LLM jobs.
                completedCursor = nil
                completedWatermark = nil
                completedFeedVersion = Self.currentCompletedFeedVersion
            } else {
                completedCursor = try container.decodeIfPresent(String.self, forKey: .completedCursor)
                completedWatermark = try container.decodeIfPresent(String.self, forKey: .completedWatermark)
                completedFeedVersion = feedVersion
            }
        }
    }
    private actor SummaryDiskWriter {
        func write(_ state: State, to url: URL) throws {
            let data = try JSONEncoder().encode(state)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }
    private var hasActiveItems: Bool {
        saved.items.values.contains { $0.window != nil && !Self.isTerminal($0.receipt?.state) }
    }
    init(directory: URL, archive: ArchiveStore, connection: AgentConnection, client: AgentClient, deferDiskLoad: Bool = false) throws {
        self.archive = archive; self.client = client
        self.expectedLibraryID = archive.libraryInstanceID
        self.expectedConnection = connection
        file = directory.appendingPathComponent("recording-summaries.json")
        if FileManager.default.fileExists(atPath: file.path) {
            if deferDiskLoad {
                saved = State(libraryID: archive.libraryInstanceID, connection: connection)
                hydrated = false
                startDeferredHydration()
            } else {
                let rawData = try Data(contentsOf: file)
                saved = try JSONDecoder().decode(State.self, from: rawData)
                guard saved.libraryID == archive.libraryInstanceID, saved.connection.hasSameIdentity(as: connection) else {
                    throw PhoneContextSync.SyncError.identity
                }
                // Compact legacy multi-MB files ONLY when terminal items actually had TimelineWindow payloads stripped.
                if saved.items.values.contains(where: \.strippedLegacyWindow) {
                    let compacted = saved
                    let writer = diskWriter
                    let targetFile = file
                    Task.detached(priority: .utility) {
                        try? await writer.write(compacted, to: targetFile)
                    }
                }
            }
        } else { saved = State(libraryID: archive.libraryInstanceID, connection: connection) }
    }

    private func startDeferredHydration() {
        guard !hydrated, hydrateTask == nil else { return }
        let targetFile = file
        let expectedLibraryID = self.expectedLibraryID
        let expectedConnection = self.expectedConnection
        let writer = diskWriter
        hydrateTask = Task { [weak self] in
            do {
                let decoded = try await Task.detached(priority: .utility) { () throws -> State in
                    let rawData = try Data(contentsOf: targetFile)
                    let state = try JSONDecoder().decode(State.self, from: rawData)
                    guard state.libraryID == expectedLibraryID,
                          state.connection.hasSameIdentity(as: expectedConnection) else {
                        throw PhoneContextSync.SyncError.identity
                    }
                    if state.items.values.contains(where: \.strippedLegacyWindow) {
                        try? await writer.write(state, to: targetFile)
                    }
                    return state
                }.value
                guard let self else { return }
                var merged = decoded
                for (revision, item) in self.saved.items {
                    merged.items[revision] = item
                }
                for (fingerprint, entry) in self.saved.byFingerprint {
                    merged.byFingerprint[fingerprint] = entry
                }
                for (eventKey, entry) in self.saved.byEvent {
                    if Self.shouldReplace(merged.byEvent[eventKey], with: entry) {
                        merged.byEvent[eventKey] = entry
                    }
                }
                for (windowKey, entry) in self.saved.byWindow {
                    if Self.shouldReplace(merged.byWindow[windowKey], with: entry) {
                        merged.byWindow[windowKey] = entry
                    }
                }
                if let cursor = self.saved.completedCursor {
                    merged.completedCursor = cursor
                }
                if let watermark = self.saved.completedWatermark {
                    merged.completedWatermark = watermark
                }
                self.saved = merged
                self.hydrated = true
                self.hydrationError = nil
                self.hydrateTask = nil
                self.onChanged?()
                if self.active, self.hasActiveItems {
                    self.refresh()
                }
            } catch {
                guard let self else { return }
                self.hydrateTask = nil
                if case PhoneContextSync.SyncError.identity = error {
                    self.hydrationError = error
                } else if error is DecodingError {
                    self.hydrationError = error
                }
                self.failure = String(localized: "录音总结缓存暂时无法读取，原数据已保留。")
                throw error
            }
        }
    }

    func ensureHydrated() async throws {
        if hydrated { return }
        if let hydrationError { throw hydrationError }
        if hydrateTask == nil { startDeferredHydration() }
        if let hydrateTask {
            try await hydrateTask.value
        }
        if let hydrationError { throw hydrationError }
    }

    func waitingMessage(for revision: String) -> String? {
        guard let receipt = saved.items[revision]?.receipt, !Self.isTerminal(receipt.state) else { return nil }
        switch receipt.error {
        case "quota": return String(localized: "模型额度已用完，恢复后会继续生成总结。")
        case "auth": return String(localized: "模型授权已失效，在 Mac 上重新验证后会继续生成总结。")
        case "rate_limit", "unavailable": return String(localized: "模型服务暂时不可用，稍后会继续生成总结。")
        default: return nil
        }
    }

    func isPending(for revision: String) -> Bool {
        guard let item = saved.items[revision],
              item.window != nil,
              !Self.isTerminal(item.receipt?.state),
              waitingMessage(for: revision) == nil else { return false }
        return true
    }

    func cachedSummaries(for revisions: [String]) -> [String: String] {
        var result: [String: String] = [:]
        for revision in revisions {
            if let receipt = saved.items[revision]?.receipt,
               receipt.state == "done",
               let text = receipt.text, !text.isEmpty {
                result[revision] = text
            }
        }
        return result
    }

    func cachedSummaries(forFingerprints fingerprints: [String]) -> [String: String] {
        var result: [String: String] = [:]
        for fingerprint in fingerprints where !fingerprint.isEmpty {
            if let entry = saved.byFingerprint[fingerprint], !entry.text.isEmpty {
                result[fingerprint] = entry.text
            }
        }
        return result
    }

    nonisolated private static func shouldReplace(_ existing: CachedEventSummary?, with incoming: CachedEventSummary) -> Bool {
        guard let existing else { return true }
        switch (existing.finished, incoming.finished) {
        case let (old?, new?):
            if new != old { return new > old }
            return (incoming.windowEndAt ?? 0) >= (existing.windowEndAt ?? 0)
        case (.none, .some):
            return true
        case (.some, .none):
            return false
        case (.none, .none):
            return (incoming.windowEndAt ?? 0) >= (existing.windowEndAt ?? 0)
        }
    }

    nonisolated private static func normalizedUUIDString(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let parsed = UUID(uuidString: trimmed) else { return nil }
        return parsed.uuidString.lowercased()
    }

    private static func singleSessionID(for window: TimelineWindow) -> UUID? {
        if let macSession = window.macEventKey?.sessionID { return macSession }
        let ids = Set(window.sources.map(\.sessionID))
        return ids.count == 1 ? ids.first : nil
    }

    private static func readableEndTimestamp(for window: TimelineWindow) -> TimeInterval {
        let readableEnd = window.paragraphs.compactMap { $0.hasReadableText ? $0.audioSource?.endDate : nil }.max() ?? window.end
        return readableEnd.timeIntervalSince1970
    }

    private static func isCoveringWindow(_ windowEndAt: TimeInterval?, window: TimelineWindow) -> Bool {
        guard let windowEndAt else { return true }
        return readableEndTimestamp(for: window) <= windowEndAt + 5.0
    }

    @discardableResult
    private static func recordEventBinding(
        into state: inout State,
        id: String,
        text: String,
        finished: TimeInterval?,
        sessionID: String?,
        firstSpanID: String?,
        windowID: String?,
        windowEndAt: TimeInterval?
    ) -> Bool {
        guard !text.isEmpty else { return false }
        let normSession = normalizedUUIDString(sessionID)
        let normFirstSpan = normalizedUUIDString(firstSpanID)
        let entry = CachedEventSummary(
            id: id,
            text: text,
            finished: finished,
            windowEndAt: windowEndAt,
            firstSpanID: normFirstSpan
        )
        var changed = false
        if let normSession, let normFirstSpan {
            let key = "\(normSession)#\(normFirstSpan)"
            if shouldReplace(state.byEvent[key], with: entry), state.byEvent[key] != entry {
                state.byEvent[key] = entry
                changed = true
            }
        }
        if let windowID, !windowID.isEmpty {
            let key = normSession.map { "\($0)#\(windowID)" } ?? windowID
            if shouldReplace(state.byWindow[key], with: entry), state.byWindow[key] != entry {
                state.byWindow[key] = entry
                changed = true
            }
        }
        return changed
    }

    /// Resolves a summary for `window` using stable Mac event identity first (`(session_id, first_span_id)`
    /// + `window.end >= window_end_at - 1s` anti-shrink guard), falling back to exact revision/fingerprint
    /// and legacy `window_id` for pre-upgrade historical summaries.
    func cachedSummary(for window: TimelineWindow, revision: String, fingerprint: String) -> TimelineCachedSummary? {
        if let receipt = saved.items[revision]?.receipt,
           receipt.state == "done",
           let text = receipt.text, !text.isEmpty {
            return TimelineCachedSummary(text: text, isCurrent: true)
        }
        let windowEnd = window.end.timeIntervalSince1970
        if let eventKey = window.macEventKey,
           let entry = saved.byEvent[eventKey.key],
           !entry.text.isEmpty {
            if let endAt = entry.windowEndAt, windowEnd < endAt - 1.0 {
                // Window shrank after a Layer 2 split: reject pre-split summary unless exact post-split text exists.
                if let exactFP = saved.byFingerprint[fingerprint], !exactFP.text.isEmpty {
                    return TimelineCachedSummary(text: exactFP.text, isCurrent: true)
                }
                return nil
            }
            return TimelineCachedSummary(
                text: entry.text,
                isCurrent: Self.isCoveringWindow(entry.windowEndAt, window: window)
            )
        }
        if !fingerprint.isEmpty, let exactFP = saved.byFingerprint[fingerprint], !exactFP.text.isEmpty {
            return TimelineCachedSummary(text: exactFP.text, isCurrent: true)
        }
        let sessionPrefix = Self.singleSessionID(for: window)?.uuidString.lowercased()
        let windowEntry = sessionPrefix.flatMap { saved.byWindow["\($0)#\(window.id.key)"] }
            ?? saved.byWindow[window.id.key]
        if let entry = windowEntry, !entry.text.isEmpty {
            if let entryFirst = entry.firstSpanID,
               let winFirst = window.macEventKey?.firstSpanID.uuidString.lowercased(),
               entryFirst != winFirst {
                return nil
            }
            if let endAt = entry.windowEndAt, windowEnd < endAt - 1.0 {
                return nil
            }
            return TimelineCachedSummary(
                text: entry.text,
                isCurrent: Self.isCoveringWindow(entry.windowEndAt, window: window)
            )
        }
        return nil
    }

    func loadCompletedSummaries(for windows: [TimelineWindow], prefetch: Bool = false) async throws {
        try await ensureHydrated()
        let completedRevisions = Set(saved.items.compactMap {
            $0.value.receipt?.state == "done" && ($0.value.receipt?.text?.isEmpty == false) ? $0.key : nil
        })
        let candidates = await Task.detached(priority: .utility) {
            windows.compactMap { window -> (TimelineWindow, String, String)? in
                guard window.canSummarize else { return nil }
                let revision = window.summaryRevision
                guard !completedRevisions.contains(revision) else { return nil }
                return (window, revision, TranscriptText.canonicalContentFingerprint(for: window.text))
            }
        }.value
        guard !candidates.isEmpty else { return }

        var missing: [(TimelineWindow, String, String)] = []
        var promotedAny = false
        var promotedState = saved
        for (window, revision, fingerprint) in candidates {
            if let hit = cachedSummary(for: window, revision: revision, fingerprint: fingerprint), hit.isCurrent {
                continue
            }
            if let cached = promotedState.byFingerprint[fingerprint], !cached.text.isEmpty {
                let receipt = RemoteSummaryReceipt(id: cached.id, revision: revision, text: cached.text)
                promotedState.items[revision] = Item(window: window, receipt: receipt)
                promotedAny = true
            } else {
                missing.append((window, revision, fingerprint))
            }
        }
        if promotedAny {
            try await commitAsync(promotedState)
            onChanged?()
        }
        guard !missing.isEmpty else { return }
        for start in stride(from: 0, to: missing.count, by: 256) {
            try Task.checkCancellation()
            let batch = missing[start..<min(start + 256, missing.count)]
            let revisions = Dictionary(batch.map { ($0.1, $0.2) }, uniquingKeysWith: { first, _ in first })
            let results = try await client.completedRecordingSummaries(
                libraryID: saved.libraryID,
                revisions: revisions,
                prefetch: prefetch
            )
            try Task.checkCancellation()
            guard !results.isEmpty else { continue }
            var updated = saved
            var matchedAny = false
            for (window, revision, fingerprint) in batch {
                guard let match = results[fingerprint], !match.text.isEmpty else { continue }
                let receipt = RemoteSummaryReceipt(id: match.id, revision: revision, text: match.text)
                updated.items[revision] = Item(window: window, receipt: receipt)
                updated.byFingerprint[fingerprint] = CachedFingerprintSummary(id: match.id, text: match.text)
                Self.recordEventBinding(
                    into: &updated,
                    id: match.id,
                    text: match.text,
                    finished: nil,
                    sessionID: match.sessionID ?? Self.singleSessionID(for: window)?.uuidString.lowercased(),
                    firstSpanID: match.firstSpanID ?? window.macEventKey?.firstSpanID.uuidString.lowercased(),
                    windowID: match.windowID ?? window.id.key,
                    windowEndAt: match.windowEndAt ?? Self.readableEndTimestamp(for: window)
                )
                matchedAny = true
            }
            guard matchedAny else { continue }
            try await commitAsync(updated)
            onChanged?()
        }
    }

    /// Incrementally pulls completed summaries from Mac (`GET /v1/summaries/completed`) into local
    /// fingerprint-indexed storage so historical days, adjacent swipes, and offline reading render immediately.
    func syncCompletedSummaries(
        minimumInterval: TimeInterval = 30,
        quickBackground: Bool = false,
        remoteWatermark: String? = nil
    ) async {
        guard !completedFeedUnsupported else { return }
        if let existing = completedSyncTask {
            if minimumInterval == 0 || remoteWatermark != nil {
                if let prev = completedSyncFollowUp {
                    completedSyncFollowUp = (
                        quickBackground: prev.quickBackground && quickBackground,
                        remoteWatermark: remoteWatermark ?? prev.remoteWatermark
                    )
                } else {
                    completedSyncFollowUp = (quickBackground: quickBackground, remoteWatermark: remoteWatermark)
                }
            }
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.completedSyncTask = nil }
            var currentMinInterval = minimumInterval
            var currentQuick = quickBackground
            var currentWatermark = remoteWatermark
            while !Task.isCancelled {
                await self.performCompletedSummariesSync(
                    minimumInterval: currentMinInterval,
                    quickBackground: currentQuick,
                    remoteWatermark: currentWatermark
                )
                guard let next = self.completedSyncFollowUp, !Task.isCancelled, !self.completedFeedUnsupported else {
                    break
                }
                self.completedSyncFollowUp = nil
                currentMinInterval = 0
                currentQuick = next.quickBackground
                currentWatermark = next.remoteWatermark
            }
        }
        completedSyncTask = task
        await task.value
    }

    private func performCompletedSummariesSync(
        minimumInterval: TimeInterval,
        quickBackground: Bool,
        remoteWatermark: String?
    ) async {
        guard !completedFeedUnsupported else { return }
        do {
            try await ensureHydrated()
        } catch {
            return
        }
        if let wm = remoteWatermark, !wm.isEmpty, saved.completedWatermark == wm {
            return
        }
        let now = Date()
        let deferBulk = shouldDeferBulkBackfill?() == true
        if deferBulk {
            // While slow DERP audio uploads are active:
            // - Opportunistic periodic calls (`minimumInterval > 0`) yield completely.
            // - Automated watermark / quickBackground catch-ups honor a 60s mid-backfill cooldown.
            // - Explicit foreground pull-to-refresh (`minimumInterval == 0 && remoteWatermark == nil && !quickBackground`)
            //   still fetches 1 compact page immediately so manual refresh is never silently dropped.
            if minimumInterval > 0 {
                return
            }
            if (remoteWatermark != nil || quickBackground),
               lastBulkBackfillHadMore,
               let lastAttempt = lastBulkBackfillAttemptAt,
               now.timeIntervalSince(lastAttempt) < 60 {
                return
            }
        }
        if minimumInterval > 0, remoteWatermark == nil {
            if let last = lastCompletedSyncAt, now.timeIntervalSince(last) < minimumInterval {
                return
            }
            if lastBulkBackfillHadMore,
               let lastAttempt = lastBulkBackfillAttemptAt,
               now.timeIntervalSince(lastAttempt) < minimumInterval {
                return
            }
        }

        let pageLimit = deferBulk ? 40 : (client.supportsLargePayloads ? 120 : 60)
        let maxPages = deferBulk ? 1 : (quickBackground ? 2 : 16)
        let timeout: TimeInterval = quickBackground ? 8 : (deferBulk ? 12 : 15)
        let initialCursor = saved.completedCursor
        var cursor = initialCursor
        var fetchedItems: [CompletedRecordingSummaryFeedItem] = []
        var sawMore = false
        var fetchedAnyPage = false
        var failedWithTransientError = false

        do {
            for _ in 0..<maxPages {
                try Task.checkCancellation()
                let page = try await client.completedRecordingSummariesFeed(
                    after: cursor,
                    limit: pageLimit,
                    prefetch: true,
                    timeout: timeout
                )
                try Task.checkCancellation()
                fetchedAnyPage = true
                if !page.items.isEmpty {
                    fetchedItems.append(contentsOf: page.items)
                }
                let nextCursor = page.cursor
                let cursorAdvanced = nextCursor != nil && nextCursor != cursor
                if let nextCursor {
                    cursor = nextCursor
                }
                sawMore = page.hasMore
                if !page.hasMore || !cursorAdvanced {
                    break
                }
            }
        } catch {
            if Task.isCancelled || AgentTransportFailure.isCancelled(error) { return }
            if case AgentClientError.http(401, _, _, _) = error {
                background()
                onAuthenticationRequired?(error)
                return
            } else if case AgentClientError.http(404, _, _, _) = error {
                completedFeedUnsupported = true
                return
            } else {
                // Record cooldown even on Page-1 failure so a slow DERP timeout does not re-fire
                // every 15s, and avoid triggering tunnel reconnect churn on a deferred summary timeout.
                lastBulkBackfillAttemptAt = Date()
                lastBulkBackfillHadMore = true
                if !(deferBulk && AgentTransportFailure.isTimeout(error)) {
                    onLinkFailure?(error)
                }
                guard fetchedAnyPage && (!fetchedItems.isEmpty || cursor != initialCursor) else { return }
                failedWithTransientError = true
                sawMore = true
            }
        }

        guard fetchedAnyPage else { return }

        // Compute pending window fingerprints off MainActor BEFORE copying `self.saved`
        // so concurrent mutations during suspension are never clobbered by a stale snapshot.
        let arrivedByFingerprint: [String: CachedFingerprintSummary] = fetchedItems.reduce(into: [:]) { acc, item in
            guard !item.fingerprint.isEmpty && !item.text.isEmpty else { return }
            acc[item.fingerprint] = CachedFingerprintSummary(id: item.id, text: item.text, finished: item.finished)
        }
        var pendingFingerprints: [(revision: String, fingerprint: String)] = []
        if !arrivedByFingerprint.isEmpty {
            let pendingEntries: [(revision: String, text: String)] = saved.items.compactMap { revision, item in
                guard !Self.isTerminal(item.receipt?.state), let window = item.window else { return nil }
                return (revision, window.text)
            }
            if !pendingEntries.isEmpty {
                pendingFingerprints = await Task.detached(priority: .utility) {
                    pendingEntries.map { ($0.revision, TranscriptText.canonicalContentFingerprint(for: $0.text)) }
                }.value
            }
        }

        var updated = saved
        var dirty = false
        var changedSummaryContent = false

        for item in fetchedItems where !item.fingerprint.isEmpty && !item.text.isEmpty {
            let entry = CachedFingerprintSummary(id: item.id, text: item.text, finished: item.finished)
            if updated.byFingerprint[item.fingerprint] != entry {
                if updated.byFingerprint[item.fingerprint]?.text != entry.text {
                    changedSummaryContent = true
                }
                updated.byFingerprint[item.fingerprint] = entry
                dirty = true
            }
            if Self.recordEventBinding(
                into: &updated,
                id: item.id,
                text: item.text,
                finished: item.finished,
                sessionID: item.sessionID,
                firstSpanID: item.firstSpanID,
                windowID: item.windowID,
                windowEndAt: item.windowEndAt
            ) {
                changedSummaryContent = true
                dirty = true
            }
        }

        for (revision, fp) in pendingFingerprints {
            guard let entry = arrivedByFingerprint[fp],
                  var item = updated.items[revision],
                  !Self.isTerminal(item.receipt?.state) else { continue }
            item.receipt = RemoteSummaryReceipt(id: entry.id, revision: revision, text: entry.text)
            item.window = nil
            updated.items[revision] = item
            dirty = true
            changedSummaryContent = true
        }

        if updated.completedCursor != cursor {
            updated.completedCursor = cursor
            dirty = true
        }
        if !failedWithTransientError && !sawMore,
           let wm = remoteWatermark, !wm.isEmpty,
           updated.completedWatermark != wm {
            updated.completedWatermark = wm
            dirty = true
        }

        lastBulkBackfillAttemptAt = Date()
        lastBulkBackfillHadMore = sawMore || failedWithTransientError
        if !failedWithTransientError && !sawMore {
            lastCompletedSyncAt = Date()
        }
        if dirty {
            try? await commitAsync(updated)
        }
        if changedSummaryContent {
            onChanged?()
        }
    }

    func summaries(for windows: [TimelineWindow]) async throws -> [String: String] {
        try await ensureHydrated()
        let eligible = windows.filter(\.canSummarize)
        guard !eligible.isEmpty else { return [:] }
        let valid = try await archive.validTimelineSummaryRevisions(eligible)
        let revisionsByWindow: [(window: TimelineWindow, revision: String, fingerprint: String)] = await Task.detached(priority: .utility) {
            eligible.map { ($0, $0.summaryRevision, TranscriptText.canonicalContentFingerprint(for: $0.text)) }
        }.value
        var updated = saved
        var changed = false
        var promotedFromFingerprintCache = false
        for (window, revision, fingerprint) in revisionsByWindow where valid.contains(revision) {
            if updated.items[revision]?.receipt?.state == "done",
               updated.items[revision]?.receipt?.text?.isEmpty == false {
                continue
            }
            if let hit = cachedSummary(for: window, revision: revision, fingerprint: fingerprint), hit.isCurrent {
                continue
            }
            if let cached = updated.byFingerprint[fingerprint], !cached.text.isEmpty {
                let receipt = RemoteSummaryReceipt(id: cached.id, revision: revision, text: cached.text)
                updated.items[revision] = Item(window: window, receipt: receipt)
                changed = true
                promotedFromFingerprintCache = true
            } else if updated.items[revision] == nil {
                // Coalesce only non-terminal superseded windows before admission; keep finished receipts intact.
                updated.items = updated.items.filter { $0.value.windowID != window.id || Self.isTerminal($0.value.receipt?.state) }
                updated.items[revision] = Item(window: window)
                changed = true
            } else if updated.items[revision]?.userRequested == false, updated.items[revision]?.receipt?.state != "done" {
                // Opening an old queued window gives this revision explicit priority.
                updated.items[revision] = Item(window: window)
                changed = true
            }
        }
        if changed {
            idlePollStreak = 0
            lastValidatedToken = nil
            try await commitAsync(updated)
            if promotedFromFingerprintCache {
                onChanged?()
            }
        }
        if active, hasActiveItems { refresh() }
        var resolved: [String: String] = [:]
        for (window, revision, fingerprint) in revisionsByWindow where valid.contains(revision) {
            if let hit = cachedSummary(for: window, revision: revision, fingerprint: fingerprint), hit.isCurrent {
                resolved[revision] = hit.text
            } else if let receipt = saved.items[revision]?.receipt,
                      receipt.state == "done",
                      let text = receipt.text, !text.isEmpty {
                resolved[revision] = text
            } else if let cached = saved.byFingerprint[fingerprint], !cached.text.isEmpty {
                resolved[revision] = cached.text
            }
        }
        return resolved
    }

    func foreground() {
        active = true
        idlePollStreak = 0
        guard polling == nil else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                self?.refresh()
                let streak = self?.idlePollStreak ?? 0
                let delaySeconds: Int = switch streak {
                case 0: 5
                case 1: 10
                case 2: 20
                default: 30
                }
                do { try await Task.sleep(for: .seconds(delaySeconds)) } catch { return }
            }
        }
    }
    func cancelCompletedSync() {
        completedSyncFollowUp = nil
        completedSyncTask?.cancel()
        completedSyncTask = nil
    }

    func background() {
        active = false; polling?.cancel(); polling = nil
        inFlight?.cancel() // Detaches only. Never cancels a Mac run.
        cancelCompletedSync()
        idlePollStreak = 0
    }
    func requestRefresh() {
        idlePollStreak = 0
        let cutoff = Date().addingTimeInterval(-45)
        pollAfter = pollAfter.filter { (lastHoldRead[$0.key] ?? .distantPast) > cutoff }
        refresh()
    }

    private func refresh() {
        guard inFlight == nil, hydrated, hasActiveItems else { return }
        inFlight = Task { [weak self] in
            guard let self else { return }
            defer { inFlight = nil }
            do {
                let progressed = try await synchronize()
                failure = nil
                idlePollStreak = progressed ? 0 : min(idlePollStreak + 1, 3)
            }
            catch is CancellationError { }
            catch {
                idlePollStreak = min(idlePollStreak + 1, 3)
                if case AgentClientError.http(401, _, _, _) = error {
                    background(); onAuthenticationRequired?(error)
                } else {
                    onLinkFailure?(error)
                }
                failure = String(localized: "录音总结尚未完成，连接 Mac 后会继续。")
            }
        }
    }
    private func synchronize() async throws -> Bool {
        try await ensureHydrated()
        var pendingWindows: [String: TimelineWindow] = [:]
        for (revision, item) in saved.items where !Self.isTerminal(item.receipt?.state) {
            if let window = item.window, pollAfter[revision, default: .distantPast] <= Date() {
                pendingWindows[revision] = window
            }
        }
        guard !pendingWindows.isEmpty else { return false }
        let pendingKeys = Set(pendingWindows.keys)
        let validatedToken = try await archive.timelineRevisionToken()
        let valid: Set<String>
        if lastValidatedToken == validatedToken, pendingKeys.isSubset(of: lastValidatedRevisions) {
            valid = lastValidatedRevisions
        } else {
            valid = try await archive.validTimelineSummaryRevisions(Array(pendingWindows.values))
            lastValidatedToken = validatedToken
            lastValidatedRevisions = valid
        }
        var updated = saved
        var dirty = false
        var madeProgress = false
        for revision in pendingWindows.keys where !valid.contains(revision) {
            updated.items[revision] = nil
            dirty = true
            madeProgress = true
        }
        if dirty { try await commitAsync(updated); dirty = false }
        let orderedRevisions = pendingWindows.keys.filter { valid.contains($0) && saved.items[$0] != nil }.sorted { lhs, rhs in
            let lStart = saved.items[lhs]?.windowID.start ?? .distantPast
            let rStart = saved.items[rhs]?.windowID.start ?? .distantPast
            return lStart == rStart ? lhs < rhs : lStart > rStart
        }
        var firstError: Error?
        var anyCompleted = false
        for revision in orderedRevisions {
            try Task.checkCancellation()
            guard let item = saved.items[revision],
                  let window = item.window,
                  !Self.isTerminal(item.receipt?.state) else { continue }
            do {
                let eventSessionID = Self.singleSessionID(for: window)
                let eventFirstSpanID = window.macEventKey?.firstSpanID ?? window.paragraphs.first(where: \.hasReadableText)?.id
                let eventEndAt = Self.readableEndTimestamp(for: window)
                let receipt: RemoteSummaryReceipt
                if let id = item.receipt?.id {
                    do {
                        receipt = try await client.recordingSummary(id: id)
                    } catch let AgentClientError.http(status, _, _, _) where status == 404 || status == 409 {
                        receipt = try await client.summarizeRecording(
                            libraryID: saved.libraryID,
                            windowID: window.id.key,
                            revision: revision,
                            text: window.text,
                            userRequested: item.userRequested,
                            sessionID: eventSessionID,
                            firstSpanID: eventFirstSpanID,
                            windowEndAt: eventEndAt
                        )
                    }
                } else {
                    receipt = try await client.summarizeRecording(
                        libraryID: saved.libraryID,
                        windowID: window.id.key,
                        revision: revision,
                        text: window.text,
                        userRequested: item.userRequested,
                        sessionID: eventSessionID,
                        firstSpanID: eventFirstSpanID,
                        windowEndAt: eventEndAt
                    )
                }
                guard receipt.revision == revision, item.receipt == nil || item.receipt?.id == receipt.id,
                      ["pending", "running", "waiting_provider", "done", "needs_review", "superseded"].contains(receipt.state),
                      receipt.state != "done" || receipt.text?.isEmpty == false else { throw AgentClientError.invalidResponse }
                if let deadline = receipt.retry_at {
                    lastHoldRead[revision] = Date()
                    pollAfter[revision] = max(Date().addingTimeInterval(45), min(Date().addingTimeInterval(300), Date(timeIntervalSince1970: deadline)))
                } else if ["quota", "auth", "rate_limit", "unavailable"].contains(receipt.error ?? "") {
                    lastHoldRead[revision] = Date()
                    pollAfter[revision] = Date().addingTimeInterval(60)
                } else {
                    lastHoldRead[revision] = nil
                    pollAfter[revision] = nil
                }
                // Re-validate against SQLite ONLY when archive.sqlite actually mutated while the
                // network request was in flight, avoiding N redundant full timelineDay rebuilds.
                let tokenAfter = try await archive.timelineRevisionToken()
                if tokenAfter != validatedToken {
                    let current = try await archive.validTimelineSummaryRevisions([window])
                    lastValidatedToken = nil
                    guard current.contains(revision), saved.items[revision] != nil else { continue }
                } else {
                    guard saved.items[revision] != nil else { continue }
                }
                if saved.items[revision]?.receipt != receipt {
                    if receipt.state == "done", let text = receipt.text, !text.isEmpty {
                        let finishedAt = Date().timeIntervalSince1970
                        let fp = await Task.detached(priority: .utility) {
                            TranscriptText.canonicalContentFingerprint(for: window.text)
                        }.value
                        saved.byFingerprint[fp] = CachedFingerprintSummary(
                            id: receipt.id,
                            text: text,
                            finished: finishedAt
                        )
                        Self.recordEventBinding(
                            into: &saved,
                            id: receipt.id,
                            text: text,
                            finished: finishedAt,
                            sessionID: eventSessionID?.uuidString.lowercased(),
                            firstSpanID: eventFirstSpanID?.uuidString.lowercased(),
                            windowID: window.id.key,
                            windowEndAt: eventEndAt
                        )
                    }
                    saved.items[revision]?.receipt = receipt
                    if Self.isTerminal(receipt.state) {
                        saved.items[revision]?.window = nil
                    }
                    dirty = true
                    madeProgress = true
                    if receipt.state == "done" { anyCompleted = true }
                }
            } catch is CancellationError {
                if dirty { try? await commitAsync(saved) }
                throw CancellationError()
            } catch {
                if case AgentClientError.http(401, _, _, _) = error {
                    if dirty { try? await commitAsync(saved) }
                    throw error
                }
                if firstError == nil { firstError = error }
            }
        }
        if dirty { try await commitAsync(saved) }
        if anyCompleted { onChanged?() }
        if let firstError { throw firstError }
        return madeProgress
    }
    private func commitAsync(_ state: State) async throws {
        let previous = saved
        persistGeneration &+= 1
        let gen = persistGeneration
        saved = state
        do {
            try await diskWriter.write(state, to: file)
        } catch {
            if persistGeneration == gen {
                saved = previous
            }
            throw error
        }
    }
}

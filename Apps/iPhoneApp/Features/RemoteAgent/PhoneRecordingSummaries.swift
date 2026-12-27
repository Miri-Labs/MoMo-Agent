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
        completedFeedUnsupported = false; lastBulkBackfillAttemptAt = nil; lastBulkBackfillHadMore = false
    }

    nonisolated private static func isTerminal(_ state: String?) -> Bool { state.map(terminalStates.contains) ?? false }

    private struct Item: Codable, Sendable {
        let windowID: TimelineWindowID
        var window: TimelineWindow?
        var receipt: RemoteSummaryReceipt?
        var userRequested: Bool
        let strippedLegacyWindow: Bool

        init(window: TimelineWindow, receipt: RemoteSummaryReceipt? = nil) {
            self.windowID = window.id
            self.window = PhoneRecordingSummaries.isTerminal(receipt?.state) ? nil : window
            self.receipt = receipt; self.userRequested = true; self.strippedLegacyWindow = false
        }

        private enum CodingKeys: String, CodingKey { case windowID, window, receipt, userRequested }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let decodedReceipt = try c.decodeIfPresent(RemoteSummaryReceipt.self, forKey: .receipt)
            let decodedWindow = try c.decodeIfPresent(TimelineWindow.self, forKey: .window)
            if let explicitID = try c.decodeIfPresent(TimelineWindowID.self, forKey: .windowID) { windowID = explicitID }
            else if let decodedWindow { windowID = decodedWindow.id }
            else { throw DecodingError.keyNotFound(CodingKeys.windowID, .init(codingPath: c.codingPath, debugDescription: "Missing windowID and window")) }
            userRequested = try c.decodeIfPresent(Bool.self, forKey: .userRequested) ?? false
            receipt = decodedReceipt
            let terminal = PhoneRecordingSummaries.isTerminal(decodedReceipt?.state)
            window = terminal ? nil : decodedWindow
            strippedLegacyWindow = terminal && decodedWindow != nil
        }
    }

    private struct CachedFingerprintSummary: Codable, Sendable, Equatable {
        let id: String, text: String, finished: TimeInterval?
        init(id: String, text: String, finished: TimeInterval? = nil) { self.id = id; self.text = text; self.finished = finished }
    }

    private struct State: Codable, Sendable {
        let libraryID: UUID
        let connection: AgentConnection
        var items: [String: Item] = [:]
        var byFingerprint: [String: CachedFingerprintSummary] = [:]
        var completedCursor: String? = nil
        var completedWatermark: String? = nil

        init(libraryID: UUID, connection: AgentConnection) { self.libraryID = libraryID; self.connection = connection }
        private enum CodingKeys: String, CodingKey { case libraryID, connection, items, byFingerprint, completedCursor, completedWatermark }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            libraryID = try c.decode(UUID.self, forKey: .libraryID)
            connection = try c.decode(AgentConnection.self, forKey: .connection)
            items = try c.decodeIfPresent([String: Item].self, forKey: .items) ?? [:]
            byFingerprint = try c.decodeIfPresent([String: CachedFingerprintSummary].self, forKey: .byFingerprint) ?? [:]
            completedCursor = try c.decodeIfPresent(String.self, forKey: .completedCursor)
            completedWatermark = try c.decodeIfPresent(String.self, forKey: .completedWatermark)
        }
    }

    private actor SummaryDiskWriter {
        func write(_ state: State, to url: URL) throws {
            try AtomicFileIO.writeProtected(try JSONEncoder().encode(state), to: url)
        }
    }

    private var hasActiveItems: Bool { saved.items.values.contains { $0.window != nil && !Self.isTerminal($0.receipt?.state) } }

    init(directory: URL, archive: ArchiveStore, connection: AgentConnection, client: AgentClient, deferDiskLoad: Bool = false) throws {
        self.archive = archive; self.client = client
        expectedLibraryID = archive.libraryInstanceID; expectedConnection = connection
        file = directory.appendingPathComponent("recording-summaries.json")
        if FileManager.default.fileExists(atPath: file.path) {
            if deferDiskLoad {
                saved = State(libraryID: archive.libraryInstanceID, connection: connection); hydrated = false
                startDeferredHydration()
            } else {
                saved = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
                guard saved.libraryID == archive.libraryInstanceID, saved.connection.hasSameIdentity(as: connection) else {
                    throw PhoneContextSync.SyncError.identity
                }
                if saved.items.values.contains(where: \.strippedLegacyWindow) {
                    let compacted = saved, writer = diskWriter, targetFile = file
                    Task.detached(priority: .utility) { try? await writer.write(compacted, to: targetFile) }
                }
            }
        } else { saved = State(libraryID: archive.libraryInstanceID, connection: connection) }
    }

    private func startDeferredHydration() {
        guard !hydrated, hydrateTask == nil else { return }
        let targetFile = file, libID = expectedLibraryID, conn = expectedConnection, writer = diskWriter
        hydrateTask = Task { [weak self] in
            do {
                let decoded = try await Task.detached(priority: .utility) { () throws -> State in
                    let state = try JSONDecoder().decode(State.self, from: Data(contentsOf: targetFile))
                    guard state.libraryID == libID, state.connection.hasSameIdentity(as: conn) else { throw PhoneContextSync.SyncError.identity }
                    if state.items.values.contains(where: \.strippedLegacyWindow) { try? await writer.write(state, to: targetFile) }
                    return state
                }.value
                guard let self else { return }
                var merged = decoded
                for (rev, item) in self.saved.items { merged.items[rev] = item }
                for (fp, entry) in self.saved.byFingerprint { merged.byFingerprint[fp] = entry }
                if let cursor = self.saved.completedCursor { merged.completedCursor = cursor }
                if let watermark = self.saved.completedWatermark { merged.completedWatermark = watermark }
                self.saved = merged; self.hydrated = true; self.hydrationError = nil; self.hydrateTask = nil
                self.onChanged?()
                if self.active, self.hasActiveItems { self.refresh() }
            } catch {
                guard let self else { return }
                self.hydrateTask = nil
                if case PhoneContextSync.SyncError.identity = error { self.hydrationError = error }
                else if error is DecodingError { self.hydrationError = error }
                self.failure = String(localized: "录音总结缓存暂时无法读取，原数据已保留。")
                throw error
            }
        }
    }

    func ensureHydrated() async throws {
        if hydrated { return }
        if let hydrationError { throw hydrationError }
        if hydrateTask == nil { startDeferredHydration() }
        if let hydrateTask { try await hydrateTask.value }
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
        guard let item = saved.items[revision], item.window != nil, !Self.isTerminal(item.receipt?.state) else { return false }
        return waitingMessage(for: revision) == nil
    }

    func cachedSummaries(for revisions: [String]) -> [String: String] {
        revisions.reduce(into: [:]) { out, rev in
            if let r = saved.items[rev]?.receipt, r.state == "done", let text = r.text, !text.isEmpty { out[rev] = text }
        }
    }

    func cachedSummaries(forFingerprints fingerprints: [String]) -> [String: String] {
        fingerprints.reduce(into: [:]) { out, fp in
            if !fp.isEmpty, let entry = saved.byFingerprint[fp], !entry.text.isEmpty { out[fp] = entry.text }
        }
    }

    func loadCompletedSummaries(for windows: [TimelineWindow], prefetch: Bool = false) async throws {
        try await ensureHydrated()
        let completedRevs = Set(saved.items.compactMap { $0.value.receipt?.state == "done" && ($0.value.receipt?.text?.isEmpty == false) ? $0.key : nil })
        let candidates = await Task.detached(priority: .utility) {
            windows.compactMap { w -> (TimelineWindow, String, String)? in
                guard w.canSummarize, !completedRevs.contains(w.summaryRevision) else { return nil }
                return (w, w.summaryRevision, TranscriptText.canonicalContentFingerprint(for: w.text))
            }
        }.value
        guard !candidates.isEmpty else { return }

        var missing: [(TimelineWindow, String, String)] = [], promotedAny = false, promotedState = saved
        for (window, revision, fp) in candidates {
            if let cached = promotedState.byFingerprint[fp], !cached.text.isEmpty {
                promotedState.items[revision] = Item(window: window, receipt: RemoteSummaryReceipt(id: cached.id, revision: revision, text: cached.text))
                promotedAny = true
            } else { missing.append((window, revision, fp)) }
        }
        if promotedAny { try await commitAsync(promotedState); onChanged?() }
        guard !missing.isEmpty else { return }

        for start in stride(from: 0, to: missing.count, by: 256) {
            try Task.checkCancellation()
            let batch = missing[start..<min(start + 256, missing.count)]
            let revMap = Dictionary(batch.map { ($0.1, $0.2) }, uniquingKeysWith: { first, _ in first })
            let results = try await client.completedRecordingSummaries(libraryID: saved.libraryID, revisions: revMap, prefetch: prefetch)
            try Task.checkCancellation()
            guard !results.isEmpty else { continue }
            var updated = saved, matchedAny = false
            for (window, revision, fp) in batch {
                guard let match = results[fp], !match.text.isEmpty else { continue }
                updated.items[revision] = Item(window: window, receipt: RemoteSummaryReceipt(id: match.id, revision: revision, text: match.text))
                updated.byFingerprint[fp] = CachedFingerprintSummary(id: match.id, text: match.text)
                matchedAny = true
            }
            if matchedAny { try await commitAsync(updated); onChanged?() }
        }
    }

    func syncCompletedSummaries(minimumInterval: TimeInterval = 30, quickBackground: Bool = false, remoteWatermark: String? = nil) async {
        guard !completedFeedUnsupported else { return }
        if let existing = completedSyncTask {
            if minimumInterval == 0 || remoteWatermark != nil {
                if let prev = completedSyncFollowUp {
                    completedSyncFollowUp = (prev.quickBackground && quickBackground, remoteWatermark ?? prev.remoteWatermark)
                } else { completedSyncFollowUp = (quickBackground, remoteWatermark) }
            }
            await existing.value; return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.completedSyncTask = nil }
            var minInt = minimumInterval, quick = quickBackground, wm = remoteWatermark
            while !Task.isCancelled {
                await self.performCompletedSummariesSync(minimumInterval: minInt, quickBackground: quick, remoteWatermark: wm)
                guard let next = self.completedSyncFollowUp, !Task.isCancelled, !self.completedFeedUnsupported else { break }
                self.completedSyncFollowUp = nil; minInt = 0; quick = next.quickBackground; wm = next.remoteWatermark
            }
        }
        completedSyncTask = task; await task.value
    }

    private func performCompletedSummariesSync(minimumInterval: TimeInterval, quickBackground: Bool, remoteWatermark: String?) async {
        guard !completedFeedUnsupported else { return }
        do { try await ensureHydrated() } catch { return }
        if let wm = remoteWatermark, !wm.isEmpty, saved.completedWatermark == wm { return }
        let now = Date(), deferBulk = shouldDeferBulkBackfill?() == true
        if deferBulk {
            if minimumInterval > 0 { return }
            if (remoteWatermark != nil || quickBackground), lastBulkBackfillHadMore,
               let last = lastBulkBackfillAttemptAt, now.timeIntervalSince(last) < 60 { return }
        }
        if minimumInterval > 0, remoteWatermark == nil {
            if let last = lastCompletedSyncAt, now.timeIntervalSince(last) < minimumInterval { return }
            if lastBulkBackfillHadMore, let last = lastBulkBackfillAttemptAt, now.timeIntervalSince(last) < minimumInterval { return }
        }

        let pageLimit = deferBulk ? 40 : (client.supportsLargePayloads ? 120 : 60)
        let maxPages = deferBulk ? 1 : (quickBackground ? 2 : 16)
        let timeout: TimeInterval = quickBackground ? 8 : (deferBulk ? 12 : 15)
        let initialCursor = saved.completedCursor
        var cursor = initialCursor, fetchedItems: [CompletedRecordingSummaryFeedItem] = []
        var sawMore = false, fetchedAnyPage = false, failedTransient = false

        do {
            for _ in 0..<maxPages {
                try Task.checkCancellation()
                let page = try await client.completedRecordingSummariesFeed(after: cursor, limit: pageLimit, prefetch: true, timeout: timeout)
                try Task.checkCancellation(); fetchedAnyPage = true
                if !page.items.isEmpty { fetchedItems.append(contentsOf: page.items) }
                let advanced = page.cursor != nil && page.cursor != cursor
                if let next = page.cursor { cursor = next }
                sawMore = page.hasMore
                if !page.hasMore || !advanced { break }
            }
        } catch {
            if Task.isCancelled || AgentTransportFailure.isCancelled(error) { return }
            if case AgentClientError.http(401, _, _, _) = error { background(); onAuthenticationRequired?(error); return }
            if case AgentClientError.http(404, _, _, _) = error { completedFeedUnsupported = true; return }
            lastBulkBackfillAttemptAt = Date(); lastBulkBackfillHadMore = true
            if !(deferBulk && AgentTransportFailure.isTimeout(error)) { onLinkFailure?(error) }
            guard fetchedAnyPage && (!fetchedItems.isEmpty || cursor != initialCursor) else { return }
            failedTransient = true; sawMore = true
        }
        guard fetchedAnyPage else { return }

        let arrivedByFP: [String: CachedFingerprintSummary] = fetchedItems.reduce(into: [:]) { acc, item in
            if !item.fingerprint.isEmpty && !item.text.isEmpty { acc[item.fingerprint] = CachedFingerprintSummary(id: item.id, text: item.text, finished: item.finished) }
        }
        var pendingFPs: [(revision: String, fingerprint: String)] = []
        if !arrivedByFP.isEmpty {
            let entries = saved.items.compactMap { rev, item -> (String, String)? in
                (!Self.isTerminal(item.receipt?.state) ? item.window.map { (rev, $0.text) } : nil)
            }
            if !entries.isEmpty {
                pendingFPs = await Task.detached(priority: .utility) { entries.map { ($0.0, TranscriptText.canonicalContentFingerprint(for: $0.1)) } }.value
            }
        }

        var updated = saved, dirty = false, changedContent = false
        for (fp, entry) in arrivedByFP where updated.byFingerprint[fp] != entry {
            if updated.byFingerprint[fp]?.text != entry.text { changedContent = true }
            updated.byFingerprint[fp] = entry; dirty = true
        }
        for (rev, fp) in pendingFPs {
            guard let entry = arrivedByFP[fp], var item = updated.items[rev], !Self.isTerminal(item.receipt?.state) else { continue }
            item.receipt = RemoteSummaryReceipt(id: entry.id, revision: rev, text: entry.text); item.window = nil
            updated.items[rev] = item; dirty = true; changedContent = true
        }
        if updated.completedCursor != cursor { updated.completedCursor = cursor; dirty = true }
        if !failedTransient && !sawMore, let wm = remoteWatermark, !wm.isEmpty, updated.completedWatermark != wm {
            updated.completedWatermark = wm; dirty = true
        }
        lastBulkBackfillAttemptAt = Date(); lastBulkBackfillHadMore = sawMore || failedTransient
        if !failedTransient && !sawMore { lastCompletedSyncAt = Date() }
        if dirty { try? await commitAsync(updated) }
        if changedContent { onChanged?() }
    }

    func summaries(for windows: [TimelineWindow]) async throws -> [String: String] {
        try await ensureHydrated()
        let eligible = windows.filter(\.canSummarize)
        guard !eligible.isEmpty else { return [:] }
        let valid = try await archive.validTimelineSummaryRevisions(eligible)
        let mapped: [(window: TimelineWindow, revision: String, fingerprint: String)] = await Task.detached(priority: .utility) {
            eligible.map { ($0, $0.summaryRevision, TranscriptText.canonicalContentFingerprint(for: $0.text)) }
        }.value
        var updated = saved, changed = false, promoted = false
        for (window, rev, fp) in mapped where valid.contains(rev) {
            if updated.items[rev]?.receipt?.state == "done", updated.items[rev]?.receipt?.text?.isEmpty == false { continue }
            if let cached = updated.byFingerprint[fp], !cached.text.isEmpty {
                updated.items[rev] = Item(window: window, receipt: RemoteSummaryReceipt(id: cached.id, revision: rev, text: cached.text))
                changed = true; promoted = true
            } else if updated.items[rev] == nil {
                updated.items = updated.items.filter { $0.value.windowID != window.id || Self.isTerminal($0.value.receipt?.state) }
                updated.items[rev] = Item(window: window); changed = true
            } else if updated.items[rev]?.userRequested == false, updated.items[rev]?.receipt?.state != "done" {
                updated.items[rev] = Item(window: window); changed = true
            }
        }
        if changed {
            idlePollStreak = 0; lastValidatedToken = nil
            try await commitAsync(updated)
            if promoted { onChanged?() }
        }
        if active, hasActiveItems { refresh() }
        return mapped.reduce(into: [:]) { out, entry in
            guard valid.contains(entry.revision) else { return }
            if let r = saved.items[entry.revision]?.receipt, r.state == "done", let t = r.text, !t.isEmpty { out[entry.revision] = t }
            else if let c = saved.byFingerprint[entry.fingerprint], !c.text.isEmpty { out[entry.revision] = c.text }
        }
    }

    func foreground() {
        active = true; idlePollStreak = 0
        guard polling == nil else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                self?.refresh()
                let delay: Int = switch self?.idlePollStreak ?? 0 { case 0: 5; case 1: 10; case 2: 20; default: 30 }
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
    }
    func cancelCompletedSync() { completedSyncFollowUp = nil; completedSyncTask?.cancel(); completedSyncTask = nil }
    func background() { active = false; polling?.cancel(); polling = nil; inFlight?.cancel(); cancelCompletedSync(); idlePollStreak = 0 }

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
                failure = nil; idlePollStreak = progressed ? 0 : min(idlePollStreak + 1, 3)
            } catch is CancellationError {}
            catch {
                idlePollStreak = min(idlePollStreak + 1, 3)
                if case AgentClientError.http(401, _, _, _) = error { background(); onAuthenticationRequired?(error) }
                else { onLinkFailure?(error) }
                failure = String(localized: "录音总结尚未完成，连接 Mac 后会继续。")
            }
        }
    }

    private func synchronize() async throws -> Bool {
        try await ensureHydrated()
        var pendingWindows: [String: TimelineWindow] = [:]
        for (rev, item) in saved.items where !Self.isTerminal(item.receipt?.state) {
            if let window = item.window, pollAfter[rev, default: .distantPast] <= Date() { pendingWindows[rev] = window }
        }
        guard !pendingWindows.isEmpty else { return false }
        let validatedToken = try await archive.timelineRevisionToken()
        let valid: Set<String>
        if lastValidatedToken == validatedToken, Set(pendingWindows.keys).isSubset(of: lastValidatedRevisions) { valid = lastValidatedRevisions }
        else {
            valid = try await archive.validTimelineSummaryRevisions(Array(pendingWindows.values))
            lastValidatedToken = validatedToken; lastValidatedRevisions = valid
        }
        var updated = saved, dirty = false, madeProgress = false
        for rev in pendingWindows.keys where !valid.contains(rev) { updated.items[rev] = nil; dirty = true; madeProgress = true }
        if dirty { try await commitAsync(updated); dirty = false }

        let ordered = pendingWindows.keys.filter { valid.contains($0) && saved.items[$0] != nil }.sorted {
            let l = saved.items[$0]?.windowID.start ?? .distantPast, r = saved.items[$1]?.windowID.start ?? .distantPast
            return l == r ? $0 < $1 : l > r
        }
        var firstError: Error?, anyCompleted = false
        for rev in ordered {
            try Task.checkCancellation()
            guard let item = saved.items[rev], let window = item.window, !Self.isTerminal(item.receipt?.state) else { continue }
            do {
                let receipt: RemoteSummaryReceipt
                if let id = item.receipt?.id {
                    do { receipt = try await client.recordingSummary(id: id) }
                    catch let AgentClientError.http(status, _, _, _) where status == 404 || status == 409 {
                        receipt = try await client.summarizeRecording(libraryID: saved.libraryID, windowID: window.id.key, revision: rev, text: window.text, userRequested: item.userRequested)
                    }
                } else {
                    receipt = try await client.summarizeRecording(libraryID: saved.libraryID, windowID: window.id.key, revision: rev, text: window.text, userRequested: item.userRequested)
                }
                guard receipt.revision == rev, item.receipt == nil || item.receipt?.id == receipt.id,
                      ["pending", "running", "waiting_provider", "done", "needs_review", "superseded"].contains(receipt.state),
                      receipt.state != "done" || receipt.text?.isEmpty == false else { throw AgentClientError.invalidResponse }
                if let deadline = receipt.retry_at {
                    lastHoldRead[rev] = Date()
                    pollAfter[rev] = max(Date().addingTimeInterval(45), min(Date().addingTimeInterval(300), Date(timeIntervalSince1970: deadline)))
                } else if ["quota", "auth", "rate_limit", "unavailable"].contains(receipt.error ?? "") {
                    lastHoldRead[rev] = Date(); pollAfter[rev] = Date().addingTimeInterval(60)
                } else { lastHoldRead[rev] = nil; pollAfter[rev] = nil }

                if try await archive.timelineRevisionToken() != validatedToken {
                    let current = try await archive.validTimelineSummaryRevisions([window])
                    lastValidatedToken = nil
                    guard current.contains(rev), saved.items[rev] != nil else { continue }
                } else { guard saved.items[rev] != nil else { continue } }

                if saved.items[rev]?.receipt != receipt {
                    if receipt.state == "done", let text = receipt.text, !text.isEmpty {
                        let fp = await Task.detached(priority: .utility) { TranscriptText.canonicalContentFingerprint(for: window.text) }.value
                        saved.byFingerprint[fp] = CachedFingerprintSummary(id: receipt.id, text: text, finished: Date().timeIntervalSince1970)
                    }
                    saved.items[rev]?.receipt = receipt
                    if Self.isTerminal(receipt.state) { saved.items[rev]?.window = nil }
                    dirty = true; madeProgress = true
                    if receipt.state == "done" { anyCompleted = true }
                }
            } catch is CancellationError { if dirty { try? await commitAsync(saved) }; throw CancellationError() }
            catch {
                if case AgentClientError.http(401, _, _, _) = error { if dirty { try? await commitAsync(saved) }; throw error }
                if firstError == nil { firstError = error }
            }
        }
        if dirty { try await commitAsync(saved) }
        if anyCompleted { onChanged?() }
        if let firstError { throw firstError }
        return madeProgress
    }

    private func commitAsync(_ state: State) async throws {
        let previous = saved; persistGeneration &+= 1; let gen = persistGeneration; saved = state
        do { try await diskWriter.write(state, to: file) }
        catch { if persistGeneration == gen { saved = previous }; throw error }
    }
}

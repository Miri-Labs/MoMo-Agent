import Foundation
import Observation
import OSLog
import MoMoArchive
import MoMoContracts

@MainActor @Observable
final class TimelineModel {
    private(set) var selectedDay = TimelineDay(Date())
    @ObservationIgnored private var observedToday = TimelineDay(Date())
    private(set) var earliestDay: TimelineDay?
    private(set) var latestDay: TimelineDay?
    private(set) var hasLoadedDateRange = false
    private(set) var days: [TimelineDay] = [TimelineDay(Date())]
    private(set) var snapshots: [TimelineDay: [TimelineWindow]] = [:]
    private(set) var listWindows: [TimelineDay: [TimelineWindow]] = [:]
    private(set) var repeatedClockRanges: [TimelineDay: Set<TimelineWindowID>] = [:]
    private(set) var loading: Set<TimelineDay> = []
    private(set) var failures: [TimelineDay: String] = [:]
    private(set) var summaries: [TimelineWindowID: Summary] = [:]
    private var staleSummaries: [TimelineWindowID: StaleSummary] = [:]
    @ObservationIgnored let archive: ArchiveStore
    @ObservationIgnored let configurationFingerprint: String?
    @ObservationIgnored private let cachedSummaries: (@MainActor ([String]) -> [String: String])?
    @ObservationIgnored private let cachedSummariesByFingerprint: (@MainActor ([String]) -> [String: String])?
    @ObservationIgnored private let summarize: (@Sendable ([TimelineWindow]) async throws -> [String: String])?
    @ObservationIgnored private var loadCounts: [TimelineDay: Int] = [:]
    @ObservationIgnored private var readRevision: UInt64 = 0
    @ObservationIgnored private var loadedRevisions: [TimelineDay: (archive: TimelineReadRevision, reads: UInt64)] = [:]
    @ObservationIgnored private var summaryQueue: [TimelineWindow] = []
    @ObservationIgnored private var summaryTask: Task<Void, Never>?
    @ObservationIgnored private var lookupTask: Task<Void, Never>?
    @ObservationIgnored private var lastLookup: (day: TimelineDay, time: Date)?
    @ObservationIgnored private var prefetchLookupTasks: [TimelineDay: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastPrefetchLookup: [TimelineDay: Date] = [:]
    @ObservationIgnored var summaryWaitingMessage: (@MainActor (String) -> String?)?
    @ObservationIgnored var isSummaryPending: (@MainActor (String) -> Bool)?
    @ObservationIgnored var loadCompletedSummaries: (@MainActor ([TimelineWindow]) async throws -> Void)?
    @ObservationIgnored var prefetchCompletedSummaries: (@MainActor ([TimelineWindow]) async throws -> Void)?

    private func hasMissingSummaries(in windows: [TimelineWindow]) -> Bool {
        windows.contains { window in
            guard window.canSummarize else { return false }
            return summary(for: window) == nil
        }
    }

    private func requestSummaries(_ day: TimelineDay, force: Bool = false) {
        guard let loadCompletedSummaries, let windows = snapshots[day], !windows.isEmpty else { return }
        guard hasMissingSummaries(in: windows) else { return }
        if !force, let lastLookup, day == lastLookup.day, Date().timeIntervalSince(lastLookup.time) < 45 { return }
        lookupTask?.cancel()
        lookupTask = Task { [weak self] in
            do {
                try await loadCompletedSummaries(windows)
                guard !Task.isCancelled else { return }
                self?.lastLookup = (day, Date())
            } catch {
                // Keep `lastLookup` unset on failure so reconnects or tab returns retry immediately.
            }
        }
    }

    private func prefetchSummaries(_ day: TimelineDay) {
        guard let prefetchCompletedSummaries, let windows = snapshots[day], !windows.isEmpty else { return }
        guard hasMissingSummaries(in: windows) else { return }
        if let last = lastPrefetchLookup[day], Date().timeIntervalSince(last) < 60 { return }
        guard prefetchLookupTasks[day] == nil else { return }
        prefetchLookupTasks[day] = Task(priority: .utility) { [weak self] in
            defer { self?.prefetchLookupTasks.removeValue(forKey: day) }
            do {
                try await prefetchCompletedSummaries(windows)
                guard !Task.isCancelled else { return }
                self?.lastPrefetchLookup[day] = Date()
            } catch {
                // Best-effort neighbor prefetch; leave cooldown unset so foreground visit retries immediately.
            }
        }
    }

    func refreshSummariesFromRemote() {
        lastLookup = nil
        lastPrefetchLookup.removeAll()
        requestSummaries(selectedDay, force: true)
    }

    @ObservationIgnored var preparePlayback: (@MainActor ([TimelineWindow]) -> Void)?
    @ObservationIgnored var onSelectedDayChanged: (@MainActor (TimelineDay) -> Void)?
    private(set) var invalidationRevision: UInt64 = 0
    @ObservationIgnored private var readingPositions: [TimelineWindowID: TimelineReadingAnchor] = [:]
    @ObservationIgnored private var readingLayouts: [TimelineWindowID: ReadingLayout] = [:]
    @ObservationIgnored private var detailRequests: [TimelineWindowID: UInt64] = [:]
    @ObservationIgnored private var nextDetailRequest: UInt64 = 0
    private(set) var processingProgress: [TimelineDay: TimelineDayProgress] = [:]
    @ObservationIgnored private var dayLoads: [TimelineDay: DayRead] = [:]
    @ObservationIgnored private var summaryFingerprints: [TimelineWindowID: (revision: String, summary: String, contentFingerprint: String)] = [:]
    @ObservationIgnored private var adjacentPreloadTask: Task<Void, Never>?
    @ObservationIgnored private var diskSaveTask: Task<Void, Never>?
    private var replacements: [TimelineWindowID: TimelineWindowID] = [:]

    private nonisolated struct DiskCacheDay: Codable, Sendable {
        let day: TimelineDay
        let snapshot: TimelineDaySnapshot
        let summaries: [String: String]?

        init(day: TimelineDay, snapshot: TimelineDaySnapshot, summaries: [String: String]? = nil) {
            self.day = day
            self.snapshot = snapshot
            self.summaries = summaries
        }
    }

    private nonisolated struct DiskCachePayload: Codable, Sendable {
        let schemaVersion: Int
        let libraryID: UUID
        let configurationFingerprint: String?
        let earlyHour: Int
        let earliestDay: TimelineDay?
        let latestDay: TimelineDay?
        let days: [DiskCacheDay]
    }

    private nonisolated static let diskCacheSchemaVersion = 1
    private nonisolated static let diskCacheMaxDays = 5
    private nonisolated static let diskCacheMaxBytes = 6 * 1024 * 1024

    private var diskCacheURL: URL {
        archive.rootURL.appendingPathComponent("Library/Caches/MoMoAgent/timeline-cache-v1.json")
    }

    struct Summary {
        let revision: String
        let text: String
        let end: Date
        let paragraphIDs: Set<UUID>
    }

    private struct StaleSummary {
        let text: String
        let end: Date
        let paragraphIDs: Set<UUID>
    }

    private func readableParagraphIDs(for window: TimelineWindow) -> Set<UUID> {
        Set(window.paragraphs.filter(\.hasReadableText).map(\.id))
    }

    private func isValidStaleSummary(_ stale: StaleSummary, for window: TimelineWindow) -> Bool {
        // Stale-while-revalidate is strictly for monotonically growing windows;
        // if a Layer 2 split shrank the window or dropped paragraphs, evict immediately.
        guard window.end >= stale.end.addingTimeInterval(-1) else { return false }
        return stale.paragraphIDs.isSubset(of: readableParagraphIDs(for: window))
    }

    private struct LoadedDay: Sendable {
        let snapshot: TimelineDaySnapshot
        let summaries: [TimelineWindowID: (revision: String, contentFingerprint: String)]
        let first: TimelineDay?
        let last: TimelineDay?
        let listWindows: [TimelineWindow]
        let repeatedClockRanges: Set<TimelineWindowID>
        let revision: TimelineReadRevision
    }

    private struct DayRead {
        let id: UUID
        let task: Task<LoadedDay, Error>
        var consumers: Set<UUID>
    }

    private func summaryIdentity(for window: TimelineWindow) -> (summary: String, contentFingerprint: String) {
        if let cached = summaryFingerprints[window.id], cached.revision == window.revision {
            return (cached.summary, cached.contentFingerprint)
        }
        let computed = window.summaryRevision
        let contentFP = TranscriptText.canonicalContentFingerprint(for: window.text)
        summaryFingerprints[window.id] = (window.revision, computed, contentFP)
        return (computed, contentFP)
    }

    private func summaryRevision(for window: TimelineWindow) -> String {
        summaryIdentity(for: window).summary
    }

    private struct ReadingLayout {
        let token: TimelineReadingLayoutToken
        let window: TimelineWindow
        let anchors: [UUID: TimelineReadingAnchor]
        let sources: Set<TimelineReadingSource>
    }

    /// A detail snapshot and its layout share one admission token. A later request or
    /// invalidation cannot install an old response or save a disappearing row's position.
    func loadWindow(_ id: TimelineWindowID, previous: TimelineWindow? = nil,
                    fallbackSources: [TimelineAudioSource] = [], preservingLayout: TimelineReadingLayoutToken? = nil)
        async throws -> (window: TimelineWindow, layout: TimelineReadingLayoutToken)? {
        if let preservingLayout, !isCurrent(preservingLayout) { throw CancellationError() }
        nextDetailRequest &+= 1
        let request = nextDetailRequest, expectedRevision = invalidationRevision
        let lookupID = previous?.id ?? id
        detailRequests[id] = request
        detailRequests[lookupID] = request
        let candidates: [TimelineWindow]
        if dayLoads[id.day] == nil,
           let loaded = loadedRevisions[id.day],
           loaded.reads == readRevision,
           let cachedWindows = snapshots[id.day],
           let currentRevision = try? await archive.timelineReadRevision(),
           loaded.archive == currentRevision {
            candidates = cachedWindows
        } else {
            candidates = try await readDay(id.day).snapshot.windows
        }
        var value = candidates.first { $0.id == lookupID }
        if value == nil {
            let paragraphIDs = Set(previous?.paragraphs.map(\.id) ?? [])
            let previousSources = previous?.sources ?? []
            let sources = previousSources.isEmpty ? fallbackSources : previousSources
            value = candidates.first { $0.paragraphs.contains { paragraphIDs.contains($0.id) } }
                ?? candidates.last { $0.sharesSource(with: sources) }
        }
        try Task.checkCancellation()
        guard expectedRevision == invalidationRevision, detailRequests[id] == request,
              detailRequests[lookupID] == request else { throw CancellationError() }
        if let preservingLayout, !isCurrent(preservingLayout) { throw CancellationError() }
        guard let value else {
            for staleID in Set([id, lookupID]) {
                readingLayouts.removeValue(forKey: staleID)
                readingPositions.removeValue(forKey: staleID)
            }
            return nil
        }
        // A request for the replacement itself may have started while the old ID was
        // resolving. Its newer admission must not be replaced by this late alias result.
        guard (detailRequests[value.id] ?? 0) <= request else { throw CancellationError() }
        detailRequests[value.id] = request
        if let preservingLayout, readingLayouts[value.id]?.token == preservingLayout,
           readingLayouts[value.id]?.window == value {
            hydrateCachedSummaries(for: [value])
            queueSummaries([value])
            return (value, preservingLayout)
        }
        return admit(value, id: id, lookupID: lookupID)
    }

    /// Seed from the already mounted day while the fresh archive query validates it.
    func cachedWindow(_ id: TimelineWindowID) -> (window: TimelineWindow, layout: TimelineReadingLayoutToken)? {
        guard let value = snapshots[id.day]?.first(where: { $0.id == (currentID(id) ?? id) }) else { return nil }
        return admit(value, id: id, lookupID: id)
    }

    private func admit(_ value: TimelineWindow, id: TimelineWindowID, lookupID: TimelineWindowID)
        -> (window: TimelineWindow, layout: TimelineReadingLayoutToken) {
        let anchors = Dictionary(uniqueKeysWithValues: value.paragraphs.filter(\.hasReadableText).map { ($0.id, TimelineReadingAnchor($0.source)) })
        let sources = Set(value.sources.map { TimelineReadingSource(sessionID: $0.sessionID, generation: $0.generation) })
        let previousID = readingLayouts[value.id] != nil ? value.id : lookupID
        if let previous = readingLayouts[previousID], previous.sources.isSubset(of: sources),
           let saved = readingPositions[previousID], anchors[saved.spanID] == saved {
            readingPositions[value.id] = saved
        } else {
            readingPositions.removeValue(forKey: value.id)
        }
        for staleID in Set([id, lookupID]) where staleID != value.id {
            readingLayouts.removeValue(forKey: staleID)
            readingPositions.removeValue(forKey: staleID)
            replacements[staleID] = value.id
        }
        let token = TimelineReadingLayoutToken(windowID: value.id, revision: value.revision, identity: UUID())
        readingLayouts[value.id] = ReadingLayout(token: token, window: value, anchors: anchors, sources: sources)
        hydrateCachedSummaries(for: [value])
        if let index = snapshots[value.id.day]?.firstIndex(where: { $0.id == value.id }),
           snapshots[value.id.day]?[index] != value {
            snapshots[value.id.day]?[index] = value
            updateListPresentation(value.id.day)
        }
        queueSummaries([value])
        return (value, token)
    }

    /// One archive day build can serve list refresh and detail navigation concurrently.
    /// Completed reads are not reused here: a new request must observe ASR edits/deletions.
    private func readDay(_ day: TimelineDay) async throws -> LoadedDay {
        try Task.checkCancellation()
        let expectedRevision = readRevision, consumer = UUID()
        var request: DayRead
        if let existing = dayLoads[day] { request = existing }
        else {
            let archive = archive, fingerprint = configurationFingerprint
            request = DayRead(id: UUID(), task: Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                // Capture before the read: a concurrent archive write must cause a later refresh.
                let revision = try await archive.timelineReadRevision()
                let snapshot = try await archive.timelineDaySnapshot(day, configurationFingerprint: fingerprint)
                try Task.checkCancellation()
                let first = try await archive.earliestTimelineDay()
                let last = try await archive.latestTimelineDay()
                var summaries: [TimelineWindowID: (revision: String, contentFingerprint: String)] = [:]
                for window in snapshot.windows where window.canSummarize {
                    try Task.checkCancellation()
                    summaries[window.id] = (
                        window.summaryRevision,
                        TranscriptText.canonicalContentFingerprint(for: window.text)
                    )
                }
                let windows = snapshot.windows.reversed().filter { !$0.omitsPunctuationOnlyResult }
                return LoadedDay(snapshot: snapshot, summaries: summaries, first: first, last: last,
                    listWindows: windows, repeatedClockRanges: TimelineDate.repeatedClockRanges(in: windows), revision: revision)
            }, consumers: [])
        }
        request.consumers.insert(consumer)
        dayLoads[day] = request
        let requestID = request.id, task = request.task
        defer { releaseRead(day, requestID: requestID, consumer: consumer) }
        let loaded = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.releaseRead(day, requestID: requestID, consumer: consumer)
            }
        }
        try Task.checkCancellation()
        guard expectedRevision == readRevision else { throw CancellationError() }
        summaryFingerprints = summaryFingerprints.filter { $0.key.day != day }
        for window in loaded.snapshot.windows {
            if let summary = loaded.summaries[window.id] {
                summaryFingerprints[window.id] = (window.revision, summary.revision, summary.contentFingerprint)
            }
        }
        if processingProgress[day] != loaded.snapshot.progress { processingProgress[day] = loaded.snapshot.progress }
        return loaded
    }

    private func releaseRead(_ day: TimelineDay, requestID: UUID, consumer: UUID) {
        guard var read = dayLoads[day], read.id == requestID else { return }
        read.consumers.remove(consumer)
        if read.consumers.isEmpty {
            read.task.cancel()
            dayLoads.removeValue(forKey: day)
        } else { dayLoads[day] = read }
    }

    private func updateListPresentation(_ day: TimelineDay) {
        let windows = snapshots[day, default: []].reversed().filter { !$0.omitsPunctuationOnlyResult }
        listWindows[day] = windows
        repeatedClockRanges[day] = TimelineDate.repeatedClockRanges(in: windows)
    }

    func isCurrent(_ layout: TimelineReadingLayoutToken) -> Bool {
        readingLayouts[layout.windowID]?.token == layout
    }

    func readingAnchor(in window: TimelineWindow, layout: TimelineReadingLayoutToken) -> UUID? {
        guard window.id == layout.windowID, window.revision == layout.revision, isCurrent(layout),
              let saved = readingPositions[window.id], readingLayouts[window.id]?.anchors[saved.spanID] == saved else { return nil }
        return saved.spanID
    }

    func rememberReadingPosition(_ spanID: UUID, in window: TimelineWindow, layout: TimelineReadingLayoutToken) {
        guard window.id == layout.windowID, window.revision == layout.revision, isCurrent(layout),
              let anchor = readingLayouts[window.id]?.anchors[spanID] else { return }
        readingPositions[window.id] = anchor
    }

    init(archive: ArchiveStore, configurationFingerprint: String?,
         cachedSummaries: (@MainActor ([String]) -> [String: String])? = nil,
         cachedSummariesByFingerprint: (@MainActor ([String]) -> [String: String])? = nil,
         summarize: (@Sendable ([TimelineWindow]) async throws -> [String: String])? = nil) {
        self.archive = archive; self.configurationFingerprint = configurationFingerprint
        self.cachedSummaries = cachedSummaries
        self.cachedSummariesByFingerprint = cachedSummariesByFingerprint
        self.summarize = summarize
        hydrateDiskCache()
    }

    private func hydrateDiskCache() {
        let url = diskCacheURL
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              data.count <= Self.diskCacheMaxBytes,
              let payload = try? JSONDecoder().decode(DiskCachePayload.self, from: data),
              payload.schemaVersion == Self.diskCacheSchemaVersion,
              payload.libraryID == archive.libraryInstanceID,
              payload.configurationFingerprint == configurationFingerprint,
              payload.earlyHour == TranscriptReadingBoundary.resolvedHour(),
              !payload.days.isEmpty else {
            return
        }
        earliestDay = payload.earliestDay
        latestDay = payload.latestDay
        hasLoadedDateRange = true
        let today = TimelineDay(Date())
        let last = max(today, payload.latestDay ?? today)
        var dates: [TimelineDay] = []
        var cursor = min(payload.earliestDay ?? today, selectedDay)
        while cursor <= last {
            dates.append(cursor)
            cursor = cursor.adding(days: 1)
        }
        if !dates.isEmpty { days = dates }
        for entry in payload.days {
            let windows = entry.snapshot.windows
            snapshots[entry.day] = windows
            processingProgress[entry.day] = entry.snapshot.progress
            updateListPresentation(entry.day)
            if let cachedDaySummaries = entry.summaries, !cachedDaySummaries.isEmpty {
                for window in windows where window.canSummarize {
                    let rev = summaryRevision(for: window)
                    if let text = cachedDaySummaries[rev], !text.isEmpty {
                        let pids = readableParagraphIDs(for: window)
                        summaries[window.id] = Summary(revision: rev, text: text, end: window.end, paragraphIDs: pids)
                        staleSummaries[window.id] = StaleSummary(text: text, end: window.end, paragraphIDs: pids)
                    }
                }
            }
            hydrateCachedSummaries(for: windows, pruneDay: entry.day)
        }
    }

    private func scheduleDiskCacheSave() {
        diskSaveTask?.cancel()
        let today = TimelineDay(Date())
        var orderedDays: [TimelineDay] = []
        for preferred in [today, selectedDay] where snapshots[preferred] != nil && !orderedDays.contains(preferred) {
            orderedDays.append(preferred)
        }
        for candidate in snapshots.keys.sorted(by: >) where !orderedDays.contains(candidate) {
            orderedDays.append(candidate)
        }
        let cachedDays: [DiskCacheDay] = orderedDays.prefix(Self.diskCacheMaxDays).compactMap { day in
            guard let windows = snapshots[day] else { return nil }
            let progress = processingProgress[day] ?? TimelineDayProgress(received: 0, processed: nil, unavailable: 0, awaitingSync: 0)
            var daySummaries: [String: String] = [:]
            for window in windows where window.canSummarize {
                let rev = summaryRevision(for: window)
                if let entry = summaries[window.id], entry.revision == rev, !entry.text.isEmpty {
                    daySummaries[rev] = entry.text
                }
            }
            return DiskCacheDay(
                day: day,
                snapshot: TimelineDaySnapshot(windows: windows, progress: progress),
                summaries: daySummaries.isEmpty ? nil : daySummaries
            )
        }
        let rootPath = archive.rootURL.path
        let cacheURL = diskCacheURL
        let payload = DiskCachePayload(
            schemaVersion: Self.diskCacheSchemaVersion,
            libraryID: archive.libraryInstanceID,
            configurationFingerprint: configurationFingerprint,
            earlyHour: TranscriptReadingBoundary.resolvedHour(),
            earliestDay: earliestDay,
            latestDay: latestDay,
            days: cachedDays
        )
        diskSaveTask = Task.detached(priority: .utility) {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard !Task.isCancelled, FileManager.default.fileExists(atPath: rootPath) else { return }
            var current = payload
            let encoder = JSONEncoder()
            var encoded = try? encoder.encode(current)
            while let data = encoded, data.count > Self.diskCacheMaxBytes, current.days.count > 1 {
                current = DiskCachePayload(
                    schemaVersion: current.schemaVersion,
                    libraryID: current.libraryID,
                    configurationFingerprint: current.configurationFingerprint,
                    earlyHour: current.earlyHour,
                    earliestDay: current.earliestDay,
                    latestDay: current.latestDay,
                    days: Array(current.days.dropLast())
                )
                encoded = try? encoder.encode(current)
            }
            guard let data = encoded, data.count <= Self.diskCacheMaxBytes, !Task.isCancelled,
                  FileManager.default.fileExists(atPath: rootPath) else { return }
            let directory = cacheURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            #if os(iOS)
            let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            #else
            let options: Data.WritingOptions = [.atomic]
            #endif
            try? data.write(to: cacheURL, options: options)
        }
    }

    func preloadAdjacentDays(around day: TimelineDay) {
        adjacentPreloadTask?.cancel()
        let today = TimelineDay(Date())
        let upper = max(today, latestDay ?? today)
        let lower = earliestDay
        let candidates = [day.adding(days: -1), day.adding(days: 1)].filter { neighbor in
            guard neighbor <= upper else { return false }
            if let lower, neighbor < lower { return false }
            return snapshots[neighbor] == nil && dayLoads[neighbor] == nil
        }
        guard !candidates.isEmpty else { return }
        adjacentPreloadTask = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            for neighbor in candidates {
                guard !Task.isCancelled, let self else { return }
                guard self.snapshots[neighbor] == nil else { continue }
                await self.load(neighbor)
            }
        }
    }

    func select(_ day: TimelineDay) {
        guard day <= max(TimelineDay(Date()), latestDay ?? TimelineDay(Date())) else { return }
        let changed = selectedDay != day
        selectedDay = day
        if changed {
            if let windows = snapshots[day] {
                hydrateCachedSummaries(for: windows)
                requestSummaries(day)
            }
            onSelectedDayChanged?(day)
        }
    }

    func handleDayBoundaryChanged() {
        invalidationRevision &+= 1
        adjacentPreloadTask?.cancel()
        adjacentPreloadTask = nil
        diskSaveTask?.cancel()
        diskSaveTask = nil
        try? FileManager.default.removeItem(at: diskCacheURL)
        discardPendingReads()
        loadedRevisions.removeAll()
        // Keep the mounted projection and reading anchors until the replacement is ready.
    }

    func currentID(_ id: TimelineWindowID?) -> TimelineWindowID? {
        guard var current = id else { return nil }
        var visited: Set<TimelineWindowID> = []
        while visited.insert(current).inserted {
            if snapshots[current.day]?.contains(where: { $0.id == current }) == true { return current }
            guard let next = replacements[current] else { break }
            current = next
        }
        return id
    }

    func summary(for window: TimelineWindow) -> String? {
        guard window.canSummarize else { return nil }
        let identity = summaryIdentity(for: window)
        if let value = summaries[window.id], value.revision == identity.summary { return value.text }
        if let text = cachedSummaries?([identity.summary])[identity.summary], !text.isEmpty { return text }
        if let text = cachedSummariesByFingerprint?([identity.contentFingerprint])[identity.contentFingerprint], !text.isEmpty { return text }
        return nil
    }

    /// Stale-while-revalidate summary for display: prefers an exact-revision summary, falling back
    /// to the last completed summary for this growing live window until the new revision finishes.
    /// Never leaks a pre-split summary onto a shrunk post-split window sharing the same `window.id`.
    func displaySummary(for window: TimelineWindow) -> String? {
        if let exact = summary(for: window) { return exact }
        guard window.canSummarize, let stale = staleSummaries[window.id],
              isValidStaleSummary(stale, for: window) else { return nil }
        return stale.text
    }

    @discardableResult
    private func hydrateCachedSummaries(for windows: [TimelineWindow], pruneDay: TimelineDay? = nil) -> Bool {
        var changed = false
        if let pruneDay {
            let validIDs = Set(windows.map(\.id))
            for existingID in summaries.keys where existingID.day == pruneDay && !validIDs.contains(existingID) {
                summaries.removeValue(forKey: existingID)
                changed = true
            }
            for existingID in staleSummaries.keys where existingID.day == pruneDay && !validIDs.contains(existingID) {
                staleSummaries.removeValue(forKey: existingID)
            }
        }
        var windowsByID: [TimelineWindowID: TimelineWindow] = Dictionary(minimumCapacity: windows.count)
        var missing: [(id: TimelineWindowID, revision: String, fingerprint: String)] = []
        for window in windows {
            windowsByID[window.id] = window
            guard window.canSummarize else {
                if summaries.removeValue(forKey: window.id) != nil { changed = true }
                staleSummaries.removeValue(forKey: window.id)
                continue
            }
            if let existingStale = staleSummaries[window.id], !isValidStaleSummary(existingStale, for: window) {
                staleSummaries.removeValue(forKey: window.id)
            }
            let identity = summaryIdentity(for: window)
            if summaries[window.id]?.revision != identity.summary {
                if let previous = summaries.removeValue(forKey: window.id) {
                    let candidate = StaleSummary(text: previous.text, end: previous.end, paragraphIDs: previous.paragraphIDs)
                    if !previous.text.isEmpty && isValidStaleSummary(candidate, for: window) {
                        staleSummaries[window.id] = candidate
                    } else {
                        staleSummaries.removeValue(forKey: window.id)
                    }
                    changed = true
                }
                missing.append((window.id, identity.summary, identity.contentFingerprint))
            }
        }
        guard !missing.isEmpty else { return changed }
        var unresolved: [(id: TimelineWindowID, revision: String, fingerprint: String)] = []
        if let cachedSummaries {
            let resolved = cachedSummaries(missing.map(\.revision))
            for item in missing {
                if let text = resolved[item.revision], !text.isEmpty, let win = windowsByID[item.id] {
                    let pids = readableParagraphIDs(for: win)
                    summaries[item.id] = Summary(revision: item.revision, text: text, end: win.end, paragraphIDs: pids)
                    staleSummaries[item.id] = StaleSummary(text: text, end: win.end, paragraphIDs: pids)
                    changed = true
                } else {
                    unresolved.append(item)
                }
            }
        } else {
            unresolved = missing
        }
        if !unresolved.isEmpty, let cachedSummariesByFingerprint {
            let resolved = cachedSummariesByFingerprint(unresolved.map(\.fingerprint))
            for item in unresolved {
                if let text = resolved[item.fingerprint], !text.isEmpty, let win = windowsByID[item.id] {
                    let pids = readableParagraphIDs(for: win)
                    summaries[item.id] = Summary(revision: item.revision, text: text, end: win.end, paragraphIDs: pids)
                    staleSummaries[item.id] = StaleSummary(text: text, end: win.end, paragraphIDs: pids)
                    changed = true
                }
            }
        }
        return changed
    }

    func refresh() async {
        let currentToday = TimelineDay(Date())
        if currentToday != observedToday { observedToday = currentToday }
        let day = selectedDay
        if let loaded = loadedRevisions[day], loaded.reads == readRevision,
           snapshots[day] != nil, failures[day] == nil, days.last == max(TimelineDay(Date()), latestDay ?? TimelineDay(Date())),
           let revision = try? await archive.timelineReadRevision(), loaded.archive == revision {
            guard !Task.isCancelled, selectedDay == day else { return }
            let currentWindows = snapshots[day, default: []]
            hydrateCachedSummaries(for: currentWindows)
            requestSummaries(day)
            return
        }
        guard !Task.isCancelled, selectedDay == day else { return }
        await load(selectedDay)
    }

    func load(_ day: TimelineDay) async {
        guard !Task.isCancelled else { return }
        if dayLoads[day] == nil,
           let loaded = loadedRevisions[day],
           loaded.reads == readRevision,
           hasLoadedDateRange,
           snapshots[day] != nil,
           failures[day] == nil,
           days.last == max(TimelineDay(Date()), latestDay ?? TimelineDay(Date())),
           let revision = try? await archive.timelineReadRevision(),
           loaded.archive == revision {
            guard !Task.isCancelled else { return }
            let currentWindows = snapshots[day, default: []]
            hydrateCachedSummaries(for: currentWindows)
            if day == selectedDay {
                preparePlayback?(currentWindows)
                requestSummaries(day)
            }
            return
        }
        loadCounts[day, default: 0] += 1
        loading.insert(day)
        defer {
            loadCounts[day, default: 0] -= 1
            if loadCounts[day, default: 0] == 0 { loadCounts.removeValue(forKey: day); loading.remove(day) }
        }
        while !Task.isCancelled {
            let expected = readRevision
            do {
                let loaded = try await readDay(day)
                let windows = loaded.snapshot.windows, first = loaded.first
                try Task.checkCancellation()
                guard expected == readRevision else { continue }
                loadedRevisions[day] = (loaded.revision, expected)
                // Hydrate already-completed summaries synchronously on MainActor BEFORE publishing
                // `listWindows[day]` so SwiftUI never flashes raw transcript text on the first frame.
                hydrateCachedSummaries(for: windows, pruneDay: day)
                if snapshots[day] != windows {
                    let ids = Set(windows.map(\.id))
                    for previous in snapshots[day, default: []] where !ids.contains(previous.id) {
                        if let replacement = windows.last(where: { $0.sharesSource(with: previous.sources) }) {
                            replacements[previous.id] = replacement.id
                        }
                    }
                    snapshots[day] = windows
                    listWindows[day] = loaded.listWindows
                    repeatedClockRanges[day] = loaded.repeatedClockRanges
                    if day == selectedDay { preparePlayback?(windows) }
                }
                failures.removeValue(forKey: day)
                let today = TimelineDay(Date())
                earliestDay = first
                latestDay = loaded.last
                let last = max(today, loaded.last ?? today)
                hasLoadedDateRange = true
                var dates: [TimelineDay] = []
                var cursor = min(earliestDay ?? today, day)
                while cursor <= last { dates.append(cursor); cursor = cursor.adding(days: 1) }
                if days != dates { days = dates }
                if snapshots.count > 10 {
                    // Never evict today's snapshot while browsing historical days so tapping "今天" renders in 0ms.
                    let oldest = snapshots.keys.filter { $0 != selectedDay && $0 != day && $0 != today }
                        .max { abs($0.date().timeIntervalSince(selectedDay.date())) < abs($1.date().timeIntervalSince(selectedDay.date())) }
                    if let oldest {
                        snapshots.removeValue(forKey: oldest); processingProgress.removeValue(forKey: oldest)
                        listWindows.removeValue(forKey: oldest); repeatedClockRanges.removeValue(forKey: oldest)
                        loadedRevisions.removeValue(forKey: oldest)
                        summaryFingerprints = summaryFingerprints.filter { $0.key.day != oldest }
                        for staleID in summaries.keys where staleID.day == oldest {
                            summaries.removeValue(forKey: staleID)
                        }
                        for staleID in staleSummaries.keys where staleID.day == oldest {
                            staleSummaries.removeValue(forKey: staleID)
                        }
                    }
                }
                if day == selectedDay { requestSummaries(day) }
                else { prefetchSummaries(day) }
                scheduleDiskCacheSave()
                return
            } catch is CancellationError {
                if !Task.isCancelled, expected != readRevision { continue }
                return
            }
            catch {
                guard !Task.isCancelled else { return }
                failures[day] = String(localized: "这一天的记录暂时无法读取，请重试。")
                return
            }
        }
    }

    func discardPendingReads(days affectedDays: Set<TimelineDay>? = nil) {
        guard let affectedDays else {
            readRevision &+= 1
            for request in dayLoads.values { request.task.cancel() }
            dayLoads.removeAll()
            return
        }
        var cancelledAny = false
        for day in affectedDays {
            if let request = dayLoads.removeValue(forKey: day) {
                request.task.cancel()
                cancelledAny = true
            }
            loadedRevisions.removeValue(forKey: day)
        }
        if cancelledAny { readRevision &+= 1 }
    }

    func invalidate(sessionID: UUID) {
        invalidationRevision &+= 1
        discardPendingReads()
        let invalidLayouts = readingLayouts.filter { $0.value.sources.contains { $0.sessionID == sessionID } }.map(\.key)
        for id in invalidLayouts {
            readingLayouts.removeValue(forKey: id)
            readingPositions.removeValue(forKey: id)
            detailRequests.removeValue(forKey: id)
        }
        for day in snapshots.keys {
            let invalid = snapshots[day, default: []].filter { $0.sources.contains { $0.sessionID == sessionID } }
            for window in invalid {
                summaries.removeValue(forKey: window.id)
                staleSummaries.removeValue(forKey: window.id)
                summaryFingerprints.removeValue(forKey: window.id)
            }
            snapshots[day]?.removeAll { $0.sources.contains { $0.sessionID == sessionID } }
            if !invalid.isEmpty { updateListPresentation(day) }
        }
        summaryQueue.removeAll { $0.sources.contains { $0.sessionID == sessionID } }
        scheduleDiskCacheSave()
    }

    func refreshCachedSummaries(day: TimelineDay? = nil) {
        let windows = snapshots.values.flatMap { $0 } + readingLayouts.values.map(\.window)
        let filtered = windows.filter { day == nil || $0.id.day == day }
        if hydrateCachedSummaries(for: filtered) {
            scheduleDiskCacheSave()
        }
    }

    private func queueSummaries(_ windows: [TimelineWindow]) {
        guard let summarize else { return }
        var queuedRevisions = Set(summaryQueue.map { summaryRevision(for: $0) })
        for window in windows where window.canSummarize && summary(for: window) == nil {
            let revision = summaryRevision(for: window)
            if queuedRevisions.insert(revision).inserted { summaryQueue.append(window) }
        }
        guard summaryTask == nil, !summaryQueue.isEmpty else { return }
        summaryTask = Task { [weak self] in
            guard let self else { return }
            defer { summaryTask = nil }
            while !summaryQueue.isEmpty {
                let windows = summaryQueue
                summaryQueue.removeAll()
                do {
                    let texts = try await summarize(windows)
                    var updatedAnySummary = false
                    for window in windows {
                        let current = snapshots[window.id.day]?.first { $0.id == window.id } ?? readingLayouts[window.id]?.window
                        let revision = summaryRevision(for: window)
                        guard let current, current.canSummarize, summaryRevision(for: current) == revision else { continue }
                        // A cache miss is not a content revision; keep the already admitted summary.
                        if let text = texts[revision] {
                            let pids = readableParagraphIDs(for: current)
                            summaries[window.id] = Summary(revision: revision, text: text, end: current.end, paragraphIDs: pids)
                            staleSummaries[window.id] = StaleSummary(text: text, end: current.end, paragraphIDs: pids)
                            updatedAnySummary = true
                        }
                    }
                    if updatedAnySummary { scheduleDiskCacheSave() }
                } catch is CancellationError { return }
                catch { Logger(subsystem: "com.momoagent.ios", category: "timeline").notice("Optional timeline summary unavailable") }
            }
        }
    }
}

nonisolated struct TimelineReadingLayoutToken: Equatable, Sendable {
    let windowID: TimelineWindowID
    let revision: String
    let identity: UUID
}

private nonisolated struct TimelineReadingAnchor: Hashable, Sendable {
    let sessionID: UUID
    let generation: Int64
    let spanID: UUID

    init(_ source: SourceReference) {
        sessionID = source.sessionID; generation = source.generation; spanID = source.spanID
    }
}

private nonisolated struct TimelineReadingSource: Hashable, Sendable {
    let sessionID: UUID
    let generation: Int64
}

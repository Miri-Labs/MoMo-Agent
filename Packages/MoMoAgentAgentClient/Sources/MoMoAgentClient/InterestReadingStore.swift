import CryptoKit
import Foundation
import ImageIO
import Observation
import Vision

@MainActor @Observable
public final class InterestReadingStore {
    public private(set) var feed: InterestReadingFeed = .empty
    public private(set) var items: [InterestReadingItem] = []
    public private(set) var todos: [TodayTodoItem] = []
    public private(set) var isTodosGenerating = false
    public private(set) var currentEdition: TodayEdition?
    public private(set) var availableDays: [String] = []
    public private(set) var editionSummaries: [TodayEditionSummary] = []
    public private(set) var editionSummaryByDay: [String: TodayEditionSummary] = [:]
    public private(set) var selectedDay: String = ""
    public private(set) var isLoadingEdition = false
    public private(set) var isRegeneratingBriefing = false
    public private(set) var isRefreshing = false
    public private(set) var hasLoaded = false
    public private(set) var error: String?
    public private(set) var pendingMutationCount = 0
    public private(set) var hasDeferredTodoSync = false

    private struct PendingTodoMutation: Codable, Equatable, Sendable {
        var day: String; let todoId: String
        var confirm, delegate, renew: Bool; var completed: Bool?; var dismiss: Bool; var sequence: UInt64
        init(day: String, todoId: String, confirm: Bool = false, delegate: Bool = false, renew: Bool = false,
             completed: Bool? = nil, dismiss: Bool = false, sequence: UInt64 = 0) {
            self.day = day; self.todoId = todoId; self.confirm = confirm; self.delegate = delegate
            self.renew = renew; self.completed = completed; self.dismiss = dismiss; self.sequence = sequence
        }
        private enum CodingKeys: String, CodingKey { case day, todoId, confirm, delegate, renew, completed, dismiss, sequence }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            day = try c.decode(String.self, forKey: .day); todoId = try c.decode(String.self, forKey: .todoId)
            confirm = try c.decodeIfPresent(Bool.self, forKey: .confirm) ?? false
            delegate = try c.decodeIfPresent(Bool.self, forKey: .delegate) ?? false
            renew = try c.decodeIfPresent(Bool.self, forKey: .renew) ?? false
            completed = try c.decodeIfPresent(Bool.self, forKey: .completed)
            dismiss = try c.decodeIfPresent(Bool.self, forKey: .dismiss) ?? false
            sequence = try c.decodeIfPresent(UInt64.self, forKey: .sequence) ?? 0
        }
    }

    private struct PendingReadingFeedback: Codable, Equatable, Sendable {
        let day, itemId, title, url, topicSlug: String
        var opened, dismissed: Bool, sequence: UInt64
    }
    private struct PendingMutationsEnvelope: Codable, Sendable {
        var version = 1, nextSequence: UInt64 = 1, todos: [PendingTodoMutation] = [], reading: [PendingReadingFeedback] = []
    }
    private struct PersistedTodayCache: Codable, Sendable {
        var version = 1, latestDay = "", editionSummaries: [TodayEditionSummary] = [], editions: [TodayEdition] = []
    }

    @MainActor @Observable fileprivate final class EditionSlot {
        var edition: TodayEdition?
        init(_ edition: TodayEdition? = nil) { self.edition = edition }
    }
    @MainActor @Observable fileprivate final class CoverImageSlot {
        var url: URL?
        init(_ url: URL? = nil) { self.url = url }
    }
    private actor VisionTitleCardClassifier {
        static let shared = VisionTitleCardClassifier()
        func classify(at fileURL: URL) -> Bool { InterestReadingStore.loadOrClassifyTitleCard(at: fileURL) }
    }

    @ObservationIgnored private var editionCache: [String: TodayEdition] = [:]
    @ObservationIgnored private var editionSlots: [String: EditionSlot] = [:]
    @ObservationIgnored private var localImageURLs: [String: URL] = [:]
    @ObservationIgnored private var visionTitleCardFlags: [String: Bool] = [:]
    @ObservationIgnored private var coverSlots: [String: CoverImageSlot] = [:]
    private var locallyDismissedIDs: Set<String> = []
    private var locallyOpenedIDs: Set<String> = []

    @ObservationIgnored public var onAuthenticationRequired: ((Error) -> Void)?
    @ObservationIgnored public var onLinkFailure: ((Error) -> Void)?
    @ObservationIgnored public var onPendingMutationsChanged: (() -> Void)?

    @ObservationIgnored private let baseDirectory: URL
    @ObservationIgnored private var scopeDirectory: URL?
    @ObservationIgnored private var client: AgentClient?
    @ObservationIgnored private var scope: String?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var refreshedAt = Date.distantPast
    @ObservationIgnored private var editionFetchedAt: [String: Date] = [:]
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var persistTask: Task<Void, Never>?
    @ObservationIgnored private var flushTask: Task<Void, Error>?
    @ObservationIgnored private var retryFlushTask: Task<Void, Never>?
    @ObservationIgnored private var flushRetryAttempt = 0
    @ObservationIgnored private var pendingTodoMutations: [String: PendingTodoMutation] = [:]
    @ObservationIgnored private var pendingReadingFeedback: [String: PendingReadingFeedback] = [:]
    @ObservationIgnored private var mutationSequence: UInt64 = 1
    @ObservationIgnored private var inFlightDayTasks: [String: Task<TodayEdition?, Never>] = [:]
    @ObservationIgnored private var deferredPrefetchTask: Task<Void, Never>?
    @ObservationIgnored private var summariesFallbackTask: Task<Void, Never>?
    @ObservationIgnored private var inFlightImages: Set<String> = []
    @ObservationIgnored private var verticalScrolling = false
    @ObservationIgnored private var scrollIdleWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private let diskQueue = DispatchQueue(label: "com.momoagent.today.disk", qos: .utility)

    private static let retryBackoffSeconds: [UInt64] = [3, 10, 25]
    private static let maxPersistedEditions = 4
    @ObservationIgnored internal var imageRetryDelay: Duration = .milliseconds(1500)

    private static let isoDayFormatter: DateFormatter = {
        let f = DateFormatter(); f.calendar = Calendar(identifier: .gregorian); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"; return f
    }()

    public var isConfigured: Bool { client != nil }
    public var hasPendingMutations: Bool { pendingMutationCount > 0 }
    public var hasPendingTodoMutations: Bool { !pendingTodoMutations.isEmpty }
    public var isGenerating: Bool { feed.generating || feed.status == "generating" }
    public var workTodos: [TodayTodoItem] { todos.filter { $0.category == .work } }
    public var lifeTodos: [TodayTodoItem] { todos.filter { $0.category == .life } }
    public var activeWorkTodos: [TodayTodoItem] { todos.filter { $0.category == .work && !$0.isAgingBacklog } }
    public var activeLifeTodos: [TodayTodoItem] { todos.filter { $0.category == .life && !$0.isAgingBacklog } }
    public var agingBacklogTodos: [TodayTodoItem] { todos.filter(\.isAgingBacklog) }
    public var suggestedTodos: [TodayTodoItem] { todos.filter(\.isSuggested) }
    public var confirmedTodos: [TodayTodoItem] { todos.filter { !$0.isSuggested } }
    public var lastUpdatedAt: Date? { (currentEdition?.updatedAt ?? currentEdition?.briefingGeneratedAt).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil } }
    public var day: String { selectedDay.isEmpty ? feed.day : selectedDay }
    public var latestDay: String { availableDays.first(where: { !$0.isEmpty }) ?? (currentEdition?.day.isEmpty == false ? currentEdition!.day : feed.day) }
    public var todayTodos: [TodayTodoItem] {
        if isViewingLatestDay { return todos }
        return availableDays.first(where: { !$0.isEmpty }).flatMap { cachedEdition(for: $0)?.todos } ?? todos
    }
    public var isViewingLatestDay: Bool { availableDays.first(where: { !$0.isEmpty }).map { selectedDay.isEmpty || selectedDay == $0 } ?? true }
    public var canStepOlder: Bool { currentDayIndex.map { $0 + 1 < availableDays.count } ?? false }
    public var canStepNewer: Bool { currentDayIndex.map { $0 > 0 } ?? false }
    private var currentDayIndex: Int? { (selectedDay.isEmpty ? availableDays.first : selectedDay).flatMap { availableDays.firstIndex(of: $0) } }

    public init(directory: URL) { self.baseDirectory = directory }

    public func cachedEdition(for day: String) -> TodayEdition? { day.isEmpty ? currentEdition : editionSlot(for: day).edition }

    private func editionSlot(for day: String) -> EditionSlot {
        if let existing = editionSlots[day] { return existing }
        let created = EditionSlot(editionCache[day]); editionSlots[day] = created; return created
    }

    private func setCachedEdition(_ edition: TodayEdition, for day: String) {
        guard !day.isEmpty else { return }
        editionCache[day] = edition
        let slot = editionSlot(for: day)
        if slot.edition != edition { slot.edition = edition }
    }

    private func coverSlot(for filename: String) -> CoverImageSlot {
        if let existing = coverSlots[filename] { return existing }
        let created = CoverImageSlot((visionTitleCardFlags[filename] == true) ? nil : localImageURLs[filename])
        coverSlots[filename] = created; return created
    }

    private func publishCoverImageState(filename: String, fileURL: URL, isTitleCard: Bool) {
        localImageURLs[filename] = fileURL; visionTitleCardFlags[filename] = isTitleCard
        let resolved: URL? = isTitleCard ? nil : fileURL
        if let existing = coverSlots[filename] { if existing.url != resolved { existing.url = resolved } }
        else if let resolved { coverSlots[filename] = CoverImageSlot(resolved) }
    }

    private func cancelTransientTasks(includePersist: Bool = false) {
        revision += 1
        refreshTask?.cancel(); refreshTask = nil
        isRefreshing = false; isTodosGenerating = false; isLoadingEdition = false; isRegeneratingBriefing = false
        pollTask?.cancel(); pollTask = nil; flushTask?.cancel(); flushTask = nil
        retryFlushTask?.cancel(); retryFlushTask = nil; flushRetryAttempt = 0
        for task in inFlightDayTasks.values { task.cancel() }; inFlightDayTasks.removeAll()
        deferredPrefetchTask?.cancel(); deferredPrefetchTask = nil
        summariesFallbackTask?.cancel(); summariesFallbackTask = nil
        inFlightImages.removeAll(); setVerticalScrolling(false)
        if includePersist { persistTask?.cancel(); persistTask = nil }
    }

    public func configure(client: AgentClient, scope: String) {
        self.client = client
        cancelTransientTasks()
        if self.scope == scope {
            if hasPendingMutations { scheduleFlush() }
            prefetchImages(for: items)
            return
        }
        persistTask?.cancel(); persistTask = nil; editionFetchedAt.removeAll(); self.scope = scope
        let scopeHash = SHA256.hash(data: Data(scope.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        let dir = baseDirectory.appendingPathComponent(scopeHash, isDirectory: true)
        self.scopeDirectory = dir
        let imagesDir = dir.appendingPathComponent("images", isDirectory: true)
        diskQueue.async { try? FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true) }

        feed = .empty; items = []; todos = []; currentEdition = nil; availableDays = []; setEditionSummaries([])
        selectedDay = ""; editionCache = [:]
        for slot in editionSlots.values where slot.edition != nil { slot.edition = nil }; editionSlots.removeAll()
        localImageURLs = [:]; visionTitleCardFlags = [:]
        for slot in coverSlots.values where slot.url != nil { slot.url = nil }; coverSlots.removeAll()
        locallyDismissedIDs = []; locallyOpenedIDs = []; pendingTodoMutations = [:]; pendingReadingFeedback = [:]
        mutationSequence = 1; pendingMutationCount = 0; hasDeferredTodoSync = false; hasLoaded = false; error = nil; refreshedAt = .distantPast

        hydrateFromDisk(dir: dir)
        prefetchImages(for: items)
        if hasPendingMutations { scheduleFlush() }
    }

    public func invalidate() {
        cancelTransientTasks(includePersist: true)
        editionFetchedAt.removeAll(); client = nil; refreshedAt = .distantPast
        if hasPendingTodoMutations { hasDeferredTodoSync = true }
    }

    public func resetForMigration() async {
        cancelTransientTasks(includePersist: true)
        editionFetchedAt.removeAll()
        client = nil; scope = nil; scopeDirectory = nil
        feed = .empty; items = []; todos = []; currentEdition = nil; availableDays = []; setEditionSummaries([])
        selectedDay = ""; editionCache = [:]
        for slot in editionSlots.values where slot.edition != nil { slot.edition = nil }; editionSlots.removeAll()
        localImageURLs = [:]; visionTitleCardFlags = [:]
        for slot in coverSlots.values where slot.url != nil { slot.url = nil }; coverSlots.removeAll()
        locallyDismissedIDs = []; locallyOpenedIDs = []; pendingTodoMutations = [:]; pendingReadingFeedback = [:]
        mutationSequence = 1; pendingMutationCount = 0; hasDeferredTodoSync = false; hasLoaded = false; error = nil; refreshedAt = .distantPast
        // Drain any already-enqueued disk writes before the data directory is swapped.
        await withCheckedContinuation { continuation in
            diskQueue.async { continuation.resume() }
        }
    }

    public func coverImageURL(for item: InterestReadingItem) -> URL? {
        guard let fn = item.imageFile, !fn.isEmpty, !item.imageIsTitleCard else { return nil }
        return coverSlot(for: fn).url
    }

    public func markStale() { refreshedAt = .distantPast; editionFetchedAt.removeAll() }

    public func setVerticalScrolling(_ active: Bool) {
        guard verticalScrolling != active else { return }
        verticalScrolling = active
        if !active && !scrollIdleWaiters.isEmpty {
            let waiters = scrollIdleWaiters; scrollIdleWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    private func waitUntilVerticalScrollIdle() async {
        guard verticalScrolling else { return }
        await withCheckedContinuation { c in if !verticalScrolling { c.resume() } else { scrollIdleWaiters.append(c) } }
    }

    public func refresh(minimumInterval: TimeInterval = 0) async {
        if let existing = refreshTask {
            await existing.value
            if hasPendingMutations { _ = await flushPendingMutations() }
            return
        }
        guard let client else { return }
        if Date().timeIntervalSince(refreshedAt) < minimumInterval {
            prefetchImages(for: items)
            if hasPendingMutations { _ = await flushPendingMutations() }
            return
        }
        let owner = revision; isRefreshing = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.revision == owner { self.isRefreshing = false; self.refreshTask = nil } }
            if self.hasPendingMutations {
                let flushed = await self.flushPendingMutations()
                guard self.revision == owner else { return }
                if !flushed && self.hasLoaded { return }
            }
            do {
                let targetDay: String? = (self.selectedDay.isEmpty || self.isViewingLatestDay) ? nil : self.selectedDay
                do {
                    let edition = try await client.todayEdition(day: targetDay, prefetch: false)
                    guard self.revision == owner else { return }
                    self.applyEdition(edition); self.refreshedAt = Date()
                    if self.error != nil { self.error = nil }
                    if edition.reading.generating || edition.todosGenerating { self.scheduleGenerationPoll(owner: owner) }
                    if edition.editionSummaries.isEmpty && self.editionSummaries.isEmpty { self.fetchLegacySummariesInBackground(using: client, owner: owner) }
                } catch AgentClientError.http(404, _, _, _) {
                    let fetched = try await client.interestReadingFeed()
                    guard self.revision == owner else { return }
                    self.applyFeed(fetched); self.refreshedAt = Date()
                    if self.error != nil { self.error = nil }
                    if fetched.generating { self.scheduleGenerationPoll(owner: owner) }
                }
            } catch {
                guard self.revision == owner else { return }
                if case AgentClientError.http(404, _, _, _) = error { self.hasLoaded = true; return }
                if !self.hasLoaded { self.error = error.localizedDescription }
            }
        }
        refreshTask = task; await task.value
    }

    public func refreshLatestTodos(minimumInterval: TimeInterval = 20) async {
        if isViewingLatestDay { await refresh(minimumInterval: minimumInterval); return }
        guard let client else { return }
        let targetLatest = latestDay
        if !targetLatest.isEmpty, let fetchedAt = editionFetchedAt[targetLatest],
           Date().timeIntervalSince(fetchedAt) < minimumInterval, editionCache[targetLatest] != nil {
            if hasPendingMutations { _ = await flushPendingMutations() }
            return
        }
        let owner = revision
        if hasPendingMutations {
            let flushed = await flushPendingMutations()
            guard revision == owner else { return }
            if !flushed && editionCache[targetLatest] != nil { return }
        }
        do {
            let edition = try await client.todayEdition(day: nil, prefetch: false)
            guard revision == owner else { return }
            let resolved = overlayPendingEdition(edition)
            if !resolved.availableDays.isEmpty, availableDays != resolved.availableDays { availableDays = resolved.availableDays }
            else if !resolved.day.isEmpty, !availableDays.contains(resolved.day) { availableDays = [resolved.day] + availableDays }
            if !resolved.editionSummaries.isEmpty, editionSummaries != resolved.editionSummaries { setEditionSummaries(resolved.editionSummaries) }
            if !resolved.day.isEmpty { setCachedEdition(resolved, for: resolved.day); editionFetchedAt[resolved.day] = Date() }
            persistFeedToDisk()
        } catch {}
    }

    public func selectLatestDay() async {
        if let latest = availableDays.first, !latest.isEmpty {
            if selectedDay != latest { await selectDay(latest) }
            return
        }
        selectedDay = ""; await refresh(minimumInterval: 0)
    }

    public func selectDay(_ day: String) async {
        let trimmed = day.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        selectedDay = trimmed
        let hadCached = editionCache[trimmed] != nil
        if let cached = editionCache[trimmed] { applyEdition(cached, persist: false) }
        guard let client else { return }
        let isLatest = availableDays.first == nil || availableDays.first == trimmed
        if hadCached && !hasPendingMutations, let fetchedAt = editionFetchedAt[trimmed],
           Date().timeIntervalSince(fetchedAt) < (isLatest ? 15 : 120) {
            prefetchAdjacentDays(around: trimmed); return
        }
        if isLatest, let existing = refreshTask, !hasPendingMutations { await existing.value; return }
        let owner = revision
        if !hadCached { isLoadingEdition = true }
        defer { if revision == owner { isLoadingEdition = false } }

        let task: Task<TodayEdition?, Never>
        if let existing = inFlightDayTasks[trimmed] {
            task = existing
        } else {
            let created = Task<TodayEdition?, Never> { @MainActor [weak self] in
                guard let self else { return nil }
                defer { self.inFlightDayTasks.removeValue(forKey: trimmed) }
                do {
                    let fetched = try await client.todayEdition(day: trimmed, prefetch: false)
                    guard self.revision == owner else { return nil }
                    self.setCachedEdition(self.overlayPendingEdition(fetched), for: trimmed)
                    self.editionFetchedAt[trimmed] = Date()
                    return fetched
                } catch {
                    guard self.revision == owner else { return nil }
                    if !hadCached && self.selectedDay == trimmed { self.error = error.localizedDescription }
                    return nil
                }
            }
            inFlightDayTasks[trimmed] = created; task = created
        }
        if let fetched = await task.value, revision == owner, selectedDay == trimmed {
            applyEdition(fetched); error = nil
            if fetched.reading.generating || fetched.todosGenerating { scheduleGenerationPoll(owner: owner) }
        }
    }

    public func stepDay(older: Bool) async {
        guard let idx = currentDayIndex else { return }
        let nextIdx = older ? idx + 1 : idx - 1
        guard availableDays.indices.contains(nextIdx) else { return }
        await selectDay(availableDays[nextIdx])
    }

    public func regenerateTodayBriefing() async {
        guard let client, !isRegeneratingBriefing else { return }
        let owner = revision; isRegeneratingBriefing = true; error = nil
        defer { if revision == owner { isRegeneratingBriefing = false } }
        do {
            try await client.regenerateBriefing(silent: true); guard revision == owner else { return }
            selectedDay = ""; refreshedAt = .distantPast
            let edition = try await client.todayEdition(day: nil, prefetch: false); guard revision == owner else { return }
            applyEdition(edition)
            if edition.reading.generating || edition.todosGenerating { scheduleGenerationPoll(owner: owner) }
            if edition.editionSummaries.isEmpty { fetchLegacySummariesInBackground(using: client, owner: owner) }
        } catch { if revision == owner { self.error = error.localizedDescription } }
    }

    public func triggerServerRefresh() async {
        guard let client else { return }
        let owner = revision; isRefreshing = true; error = nil
        defer { if revision == owner { isRefreshing = false } }
        do {
            let updated = try await client.refreshInterestReading(day: selectedDay.isEmpty ? nil : selectedDay, wait: false)
            guard revision == owner else { return }
            applyFeed(updated); refreshedAt = Date()
            if updated.generating { scheduleGenerationPoll(owner: owner) }
        } catch { if revision == owner { self.error = error.localizedDescription } }
    }

    private func recordReadingAction(_ item: InterestReadingItem, opened: Bool, dismissed: Bool) {
        if opened { locallyOpenedIDs.insert(item.id); if let i = items.firstIndex(where: { $0.id == item.id }) { items[i].opened = true } }
        if dismissed { locallyDismissedIDs.insert(item.id); items.removeAll { $0.id == item.id } }
        syncCurrentEditionReading(); persistFeedToDisk()
        enqueueReadingFeedback(item: item, opened: opened, dismissed: dismissed); persistOutboxToDisk(); scheduleFlush()
    }

    public func markOpened(_ item: InterestReadingItem) { recordReadingAction(item, opened: true, dismissed: false) }
    public func dismiss(_ item: InterestReadingItem) { recordReadingAction(item, opened: false, dismissed: true) }

    // MARK: - Work & Life Todo Mutations (Offline-First Optimistic + Persistent Outbox)

    private func mutateTodo(day targetDay: String, id: String, optimistic: (inout [TodayTodoItem]) -> Void, outbox: (inout PendingTodoMutation) -> Void) {
        applyOptimisticTodoChange(day: targetDay, id: id, mutate: optimistic)
        enqueueTodoMutation(day: targetDay, id: id, update: outbox)
        persistOutboxToDisk(); scheduleFlush()
    }

    public func confirmTodo(_ item: TodayTodoItem) {
        mutateTodo(day: resolvedTodoDay(for: item), id: item.id,
                   optimistic: { if let i = $0.firstIndex(where: { $0.id == item.id }) { $0[i].status = .confirmed } },
                   outbox: { $0.confirm = true; $0.dismiss = false })
    }

    public func delegateTodo(_ item: TodayTodoItem) {
        mutateTodo(day: resolvedTodoDay(for: item), id: item.id,
                   optimistic: { if let i = $0.firstIndex(where: { $0.id == item.id }) { $0[i].status = .confirmed } },
                   outbox: { $0.delegate = true; $0.confirm = true; $0.dismiss = false })
    }

    public func toggleTodo(_ item: TodayTodoItem) {
        let targetDay = resolvedTodoDay(for: item)
        let next = !(liveTodo(day: targetDay, id: item.id)?.completed ?? item.completed)
        mutateTodo(day: targetDay, id: item.id,
                   optimistic: { if let i = $0.firstIndex(where: { $0.id == item.id }) { $0[i].completed = next; if next { $0[i].status = .confirmed; $0[i].completionHint = "" } } },
                   outbox: { $0.completed = next; if next { $0.confirm = true }; $0.dismiss = false })
    }

    public func renewTodo(_ item: TodayTodoItem) {
        let activeDay = day.isEmpty ? resolvedTodoDay(for: item) : day
        mutateTodo(day: activeDay, id: item.id,
                   optimistic: { if let i = $0.firstIndex(where: { $0.id == item.id }) { $0[i].day = activeDay; $0[i].carriedDays = 0; $0[i].completionHint = ""; $0[i].status = .confirmed } },
                   outbox: { $0.renew = true; $0.confirm = true; $0.dismiss = false })
    }

    public func dismissTodo(_ item: TodayTodoItem) {
        mutateTodo(day: resolvedTodoDay(for: item), id: item.id,
                   optimistic: { $0.removeAll { $0.id == item.id } },
                   outbox: { $0.dismiss = true; $0.confirm = false; $0.delegate = false; $0.renew = false; $0.completed = nil })
    }

    public func addTodo(category: TodayTodoCategory, title: String, detail: String = "", due: String = "") async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let activeDay = day.isEmpty ? Self.isoDayFormatter.string(from: Date()) : day
        let tempID = "td_tmp_\(UUID().uuidString.prefix(8))"
        let optimistic = TodayTodoItem(id: tempID, day: activeDay, category: category, title: trimmed,
                                       detail: detail.trimmingCharacters(in: .whitespacesAndNewlines),
                                       due: due.trimmingCharacters(in: .whitespacesAndNewlines), source: "手动添加",
                                       status: .confirmed, completed: false, origin: "manual")
        todos.append(optimistic); todos = Self.sortedTodos(todos); syncCurrentEditionTodos(); persistFeedToDisk()
        guard let client else { return }
        let owner = revision
        do {
            let created = try await client.addTodayTodo(day: activeDay, category: category, title: trimmed, detail: optimistic.detail, due: optimistic.due)
            guard revision == owner else { return }
            if let idx = todos.firstIndex(where: { $0.id == tempID }) { todos[idx] = created } else { todos.append(created) }
            todos = Self.sortedTodos(todos); syncCurrentEditionTodos(); persistFeedToDisk()
        } catch {
            guard revision == owner else { return }
            todos.removeAll { $0.id == tempID }; syncCurrentEditionTodos(); self.error = error.localizedDescription
        }
    }

    @discardableResult
    public func flushPendingMutations() async -> Bool { (try? await synchronizePendingMutations()) != nil }

    public func synchronizePendingMutations() async throws {
        while true {
            if let existing = flushTask { try await existing.value; if !hasPendingMutations { return }; continue }
            guard hasPendingMutations else { hasDeferredTodoSync = false; return }
            guard let client else { if hasPendingTodoMutations { hasDeferredTodoSync = true }; throw URLError(.notConnectedToInternet) }
            retryFlushTask?.cancel(); retryFlushTask = nil
            let owner = revision
            let task = Task<Void, Error> { @MainActor [weak self] in
                guard let self else { return }
                defer { if self.revision == owner { self.flushTask = nil } }
                try await self.drainOutbox(using: client, owner: owner)
            }
            flushTask = task; try await task.value
            if !hasPendingMutations { return }
        }
    }

    public func refreshTodos() async {
        guard let client else { return }
        let owner = revision; isTodosGenerating = true; error = nil
        if hasPendingMutations { _ = await flushPendingMutations(); guard revision == owner else { return } }
        do {
            let targetDay = selectedDay.isEmpty ? nil : selectedDay
            let result = try await client.refreshTodayTodos(day: targetDay, wait: false)
            guard revision == owner else { return }
            todos = overlayPendingTodos(result.todos, day: targetDay ?? currentEdition?.day ?? day)
            isTodosGenerating = result.generating; syncCurrentEditionTodos(); persistFeedToDisk()
            if result.generating { scheduleGenerationPoll(owner: owner) }
        } catch { if revision == owner { isTodosGenerating = false; self.error = error.localizedDescription } }
    }

    internal func waitForPendingDiskWrites() async {
        await persistTask?.value
        await withCheckedContinuation { c in diskQueue.async { c.resume() } }
    }

    // MARK: - Outbox Coalescing, Overlay & Serial Flush

    private func resolvedTodoDay(for item: TodayTodoItem) -> String {
        !item.day.isEmpty ? item.day : (!day.isEmpty ? day : Self.isoDayFormatter.string(from: Date()))
    }
    private func liveTodo(day targetDay: String, id: String) -> TodayTodoItem? {
        todos.first { $0.id == id } ?? editionCache[targetDay]?.todos.first { $0.id == id }
    }

    private func applyOptimisticTodoChange(day targetDay: String, id: String, mutate: (inout [TodayTodoItem]) -> Void) {
        let activeDay = currentEdition?.day ?? day
        if activeDay.isEmpty || activeDay == targetDay || todos.contains(where: { $0.id == id }) {
            mutate(&todos); todos = Self.sortedTodos(todos); syncCurrentEditionTodos()
        }
        if let cached = editionCache[targetDay], currentEdition?.day != targetDay {
            var updated = cached.todos; mutate(&updated)
            setCachedEdition(Self.copyEdition(cached, todos: Self.sortedTodos(updated)), for: targetDay)
        }
        persistFeedToDisk(immediate: true)
    }

    private func nextMutationSequence() -> UInt64 { defer { mutationSequence &+= 1 }; return mutationSequence }

    private func enqueueTodoMutation(day targetDay: String, id: String, update: (inout PendingTodoMutation) -> Void) {
        var entry = pendingTodoMutations[id] ?? PendingTodoMutation(day: targetDay, todoId: id)
        entry.day = targetDay; update(&entry); entry.sequence = nextMutationSequence()
        pendingTodoMutations[id] = entry; flushRetryAttempt = 0
        if client == nil { hasDeferredTodoSync = true }
        updatePendingSyncMetrics(); onPendingMutationsChanged?()
    }

    private func enqueueReadingFeedback(item: InterestReadingItem, opened: Bool, dismissed: Bool) {
        var entry = pendingReadingFeedback[item.id] ?? PendingReadingFeedback(
            day: item.day.isEmpty ? day : item.day, itemId: item.id, title: item.title, url: item.url, topicSlug: item.topicSlug,
            opened: false, dismissed: false, sequence: 0)
        if opened { entry.opened = true }; if dismissed { entry.dismissed = true }
        entry.sequence = nextMutationSequence(); pendingReadingFeedback[item.id] = entry
        flushRetryAttempt = 0; updatePendingSyncMetrics(); onPendingMutationsChanged?()
    }

    private func updatePendingSyncMetrics() {
        pendingMutationCount = pendingTodoMutations.count + pendingReadingFeedback.count
        if pendingTodoMutations.isEmpty { hasDeferredTodoSync = false }
    }

    private func scheduleFlush() {
        guard hasPendingMutations else { return }
        guard client != nil else { if hasPendingTodoMutations { hasDeferredTodoSync = true }; return }
        guard flushTask == nil else { return }
        let owner = revision
        Task { @MainActor [weak self] in guard let self, self.revision == owner else { return }; _ = await self.flushPendingMutations() }
    }

    private func scheduleRetryFlush(owner: Int) {
        guard flushRetryAttempt < Self.retryBackoffSeconds.count else { return }
        let delay = Self.retryBackoffSeconds[flushRetryAttempt]; flushRetryAttempt += 1
        retryFlushTask?.cancel()
        retryFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, self.revision == owner, self.client != nil, self.hasPendingMutations else { return }
            self.retryFlushTask = nil; _ = await self.flushPendingMutations()
        }
    }

    private func handleOutboxError(_ error: Error, owner: Int, isTodo: Bool, dropIfPermanent: () -> Void) throws {
        guard revision == owner else { throw CancellationError() }
        if case let AgentClientError.http(st, _, _, _) = error, [400, 404, 410, 422].contains(st) {
            dropIfPermanent(); updatePendingSyncMetrics(); persistOutboxToDisk(); return
        }
        if isTodo { hasDeferredTodoSync = true }
        if case let AgentClientError.http(st, _, _, _) = error, [401, 403].contains(st) { onAuthenticationRequired?(error) }
        else { onLinkFailure?(error); scheduleRetryFlush(owner: owner) }
        throw error
    }

    private func drainOutbox(using client: AgentClient, owner: Int) async throws {
        while true {
            guard revision == owner else { throw CancellationError() }
            if let next = pendingTodoMutations.values.min(by: { $0.sequence < $1.sequence }) {
                do {
                    let serverItem = try await sendTodoMutation(next, via: client)
                    guard revision == owner else { throw CancellationError() }
                    flushRetryAttempt = 0
                    if pendingTodoMutations[next.todoId]?.sequence == next.sequence {
                        pendingTodoMutations.removeValue(forKey: next.todoId); updatePendingSyncMetrics(); persistOutboxToDisk()
                        if let serverItem { reconcileServerTodo(serverItem) }
                    }
                    continue
                } catch {
                    try handleOutboxError(error, owner: owner, isTodo: true) {
                        if pendingTodoMutations[next.todoId]?.sequence == next.sequence { pendingTodoMutations.removeValue(forKey: next.todoId) }
                    }
                    continue
                }
            }
            if let next = pendingReadingFeedback.values.min(by: { $0.sequence < $1.sequence }) {
                do {
                    try await sendReadingFeedback(next, via: client)
                    guard revision == owner else { throw CancellationError() }
                    flushRetryAttempt = 0
                    if pendingReadingFeedback[next.itemId]?.sequence == next.sequence {
                        pendingReadingFeedback.removeValue(forKey: next.itemId); updatePendingSyncMetrics(); persistOutboxToDisk()
                    }
                    continue
                } catch {
                    try handleOutboxError(error, owner: owner, isTodo: false) {
                        if pendingReadingFeedback[next.itemId]?.sequence == next.sequence { pendingReadingFeedback.removeValue(forKey: next.itemId) }
                    }
                    continue
                }
            }
            flushRetryAttempt = 0; hasDeferredTodoSync = false; updatePendingSyncMetrics(); return
        }
    }

    private func sendTodoMutation(_ m: PendingTodoMutation, via client: AgentClient) async throws -> TodayTodoItem? {
        if m.dismiss { try await client.dismissTodayTodo(day: m.day, id: m.todoId); return nil }
        var latest: TodayTodoItem?
        if m.renew {
            do { latest = try await client.renewTodayTodo(day: m.day, id: m.todoId) }
            catch let AgentClientError.http(st, _, _, _) where st == 404 || st == 405 { latest = try await client.confirmTodayTodo(day: m.day, id: m.todoId) }
        }
        if m.delegate {
            do { latest = try await client.delegateTodayTodo(day: m.day, id: m.todoId) }
            catch let AgentClientError.http(st, _, _, _) where st == 404 || st == 405 { latest = try await client.confirmTodayTodo(day: m.day, id: m.todoId) }
        } else if m.confirm && !m.renew && m.completed != true {
            latest = try await client.confirmTodayTodo(day: m.day, id: m.todoId)
        }
        if let completed = m.completed { latest = try await client.toggleTodayTodo(day: m.day, id: m.todoId, completed: completed) }
        return latest
    }

    private func sendReadingFeedback(_ f: PendingReadingFeedback, via client: AgentClient) async throws {
        let stub = InterestReadingItem(id: f.itemId, day: f.day, title: f.title, source: "", url: f.url, hook: "", reason: "", topicSlug: f.topicSlug, opened: f.opened)
        if f.opened && !f.dismissed { try await client.recordInterestReadingFeedback(item: stub, action: .opened) }
        if f.dismissed { try await client.recordInterestReadingFeedback(item: stub, action: .dismissed) }
    }

    private func reconcileServerTodo(_ updated: TodayTodoItem) {
        let targetDay = updated.day.isEmpty ? day : updated.day
        guard pendingTodoMutations[updated.id] == nil else { return }
        if let idx = todos.firstIndex(where: { $0.id == updated.id }) {
            todos[idx] = updated; todos = Self.sortedTodos(todos); syncCurrentEditionTodos(); persistFeedToDisk()
        } else if let cached = editionCache[targetDay], let idx = cached.todos.firstIndex(where: { $0.id == updated.id }) {
            var list = cached.todos; list[idx] = updated
            setCachedEdition(Self.copyEdition(cached, todos: Self.sortedTodos(list)), for: targetDay)
        }
    }

    private func overlayPendingEdition(_ edition: TodayEdition) -> TodayEdition {
        let feed = InterestReadingFeed(day: edition.reading.day, status: edition.reading.status, generatedAt: edition.reading.generatedAt,
                                       items: overlayPendingReading(edition.reading.items), generating: edition.reading.generating)
        return Self.copyEdition(edition, reading: feed, todos: overlayPendingTodos(edition.todos, day: edition.day))
    }

    private func overlayPendingTodos(_ source: [TodayTodoItem], day targetDay: String) -> [TodayTodoItem] {
        guard !pendingTodoMutations.isEmpty else { return Self.sortedTodos(source) }
        return Self.sortedTodos(source.compactMap { item in
            guard let p = pendingTodoMutations[item.id] else { return item }
            if p.dismiss { return nil }
            var copy = item
            if p.renew { copy.carriedDays = 0; copy.completionHint = ""; copy.status = .confirmed }
            if let completed = p.completed { copy.completed = completed; if completed { copy.completionHint = "" } }
            if p.confirm || p.delegate || p.completed == true { copy.status = .confirmed }
            return copy
        })
    }

    private func overlayPendingReading(_ source: [InterestReadingItem]) -> [InterestReadingItem] {
        source.filter { !locallyDismissedIDs.contains($0.id) && pendingReadingFeedback[$0.id]?.dismissed != true }.map { item in
            var copy = item
            if locallyOpenedIDs.contains(copy.id) || pendingReadingFeedback[copy.id]?.opened == true { copy.opened = true }
            return copy
        }
    }

    private static func sortedTodos(_ source: [TodayTodoItem]) -> [TodayTodoItem] {
        source.sorted { $0.completed != $1.completed ? (!$0.completed && $1.completed) : ($0.category != $1.category ? $0.category == .work : false) }
    }

    private static func copyEdition(_ ed: TodayEdition, day: String? = nil, reading: InterestReadingFeed? = nil, todos: [TodayTodoItem]? = nil,
                                    todosGenerating: Bool? = nil, availableDays: [String]? = nil, editionSummaries: [TodayEditionSummary]? = nil) -> TodayEdition {
        TodayEdition(day: day ?? ed.day, briefingMarkdown: ed.briefingMarkdown, briefingGeneratedAt: ed.briefingGeneratedAt,
                     todosUpdatedAt: ed.todosUpdatedAt, updatedAt: ed.updatedAt, reading: reading ?? ed.reading,
                     todos: todos ?? ed.todos, todosGenerating: todosGenerating ?? ed.todosGenerating,
                     availableDays: availableDays ?? ed.availableDays, editionSummaries: editionSummaries ?? ed.editionSummaries)
    }

    private func syncCurrentEditionTodos() {
        guard let cur = currentEdition else { return }
        let updated = Self.copyEdition(cur, todos: todos, todosGenerating: isTodosGenerating)
        currentEdition = updated; if !updated.day.isEmpty { setCachedEdition(updated, for: updated.day) }
    }

    private func syncCurrentEditionReading() {
        guard let cur = currentEdition else { return }
        let nextFeed = InterestReadingFeed(day: cur.reading.day, status: items.isEmpty && cur.reading.status == "ready" ? "empty" : cur.reading.status,
                                           generatedAt: cur.reading.generatedAt, items: items, generating: cur.reading.generating)
        let updated = Self.copyEdition(cur, reading: nextFeed)
        currentEdition = updated; if !updated.day.isEmpty { setCachedEdition(updated, for: updated.day) }
    }

    // MARK: - Private helpers

    private func setEditionSummaries(_ summaries: [TodayEditionSummary]) {
        guard editionSummaries != summaries else { return }
        editionSummaries = summaries
        editionSummaryByDay = Dictionary(summaries.map { ($0.day, $0) }, uniquingKeysWith: { _, latest in latest })
    }

    private func applyEdition(_ edition: TodayEdition, persist: Bool = true) {
        let wasViewingLatest = isViewingLatestDay
        let resolved = overlayPendingEdition(edition)
        var stateChanged = false
        if currentEdition != resolved { currentEdition = resolved; stateChanged = true }
        if todos != resolved.todos { todos = resolved.todos; stateChanged = true }
        if isTodosGenerating != resolved.todosGenerating { isTodosGenerating = resolved.todosGenerating; stateChanged = true }
        if !resolved.editionSummaries.isEmpty, editionSummaries != resolved.editionSummaries { setEditionSummaries(resolved.editionSummaries); stateChanged = true }
        let nextAvailableDays: [String]? = !resolved.availableDays.isEmpty ? resolved.availableDays
            : (!resolved.editionSummaries.isEmpty ? resolved.editionSummaries.map(\.day)
               : (!resolved.day.isEmpty && !availableDays.contains(resolved.day) ? [resolved.day] : nil))
        if let nextAvailableDays, availableDays != nextAvailableDays { availableDays = nextAvailableDays; stateChanged = true }
        if !resolved.day.isEmpty {
            if editionCache[resolved.day] != resolved { setCachedEdition(resolved, for: resolved.day); stateChanged = true }
            if persist { editionFetchedAt[resolved.day] = Date() }
            if (selectedDay.isEmpty || (wasViewingLatest && resolved.day >= selectedDay)) && selectedDay != resolved.day {
                selectedDay = resolved.day; stateChanged = true
            }
        }
        applyFeed(resolved.reading, persist: persist, onlyPersistIfChanged: !stateChanged)
        if !resolved.day.isEmpty { prefetchAdjacentDays(around: resolved.day) }
    }

    private func fetchLegacySummariesInBackground(using client: AgentClient, owner: Int) {
        summariesFallbackTask?.cancel()
        summariesFallbackTask = Task(priority: .utility) { @MainActor [weak self] in
            guard let self, self.revision == owner else { return }
            defer { if self.revision == owner { self.summariesFallbackTask = nil } }
            guard let summaries = try? await client.todayEditions(limit: 30), !Task.isCancelled, self.revision == owner, !summaries.isEmpty else { return }
            self.setEditionSummaries(summaries)
            let nextDays = summaries.map(\.day); if self.availableDays != nextDays { self.availableDays = nextDays }
            self.persistFeedToDisk()
        }
    }

    private func applyFeed(_ next: InterestReadingFeed, persist: Bool = true, onlyPersistIfChanged: Bool = false) {
        var feedChanged = false
        if feed != next { feed = next; feedChanged = true }
        if !hasLoaded { hasLoaded = true; feedChanged = true }
        let visible = overlayPendingReading(next.items)
        if items != visible { items = visible; feedChanged = true }
        if let cur = currentEdition, cur.day == next.day || cur.day.isEmpty {
            let updatedFeed = InterestReadingFeed(day: next.day, status: next.status, generatedAt: next.generatedAt, items: visible, generating: next.generating)
            let updated = Self.copyEdition(cur, day: cur.day.isEmpty ? next.day : cur.day, reading: updatedFeed, todosGenerating: isTodosGenerating)
            if currentEdition != updated { currentEdition = updated; feedChanged = true }
            if !updated.day.isEmpty, editionCache[updated.day] != updated { setCachedEdition(updated, for: updated.day); feedChanged = true }
        }
        if persist && (!onlyPersistIfChanged || feedChanged) { persistFeedToDisk() }
        prefetchImages(for: visible)
    }

    private func prefetchAdjacentDays(around centerDay: String) {
        guard let client, let idx = availableDays.firstIndex(of: centerDay) else { return }
        let missing = [idx + 1, idx - 1].compactMap { availableDays.indices.contains($0) ? availableDays[$0] : nil }
            .filter { editionCache[$0] == nil && inFlightDayTasks[$0] == nil }
        guard !missing.isEmpty else { return }
        let owner = revision; deferredPrefetchTask?.cancel()
        deferredPrefetchTask = Task(priority: .utility) { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, !Task.isCancelled, self.revision == owner, self.client != nil else { return }
            await self.waitUntilVerticalScrollIdle()
            guard !Task.isCancelled, self.revision == owner, self.client != nil else { return }
            self.deferredPrefetchTask = nil
            for targetDay in missing where self.editionCache[targetDay] == nil && self.inFlightDayTasks[targetDay] == nil {
                self.inFlightDayTasks[targetDay] = Task<TodayEdition?, Never>(priority: .utility) { @MainActor [weak self] in
                    defer { self?.inFlightDayTasks.removeValue(forKey: targetDay) }
                    guard let self, self.revision == owner,
                          let fetched = try? await client.todayEdition(day: targetDay, prefetch: true), self.revision == owner else { return nil }
                    await self.waitUntilVerticalScrollIdle()
                    guard !Task.isCancelled, self.revision == owner else { return nil }
                    let resolved = self.overlayPendingEdition(fetched)
                    self.setCachedEdition(resolved, for: targetDay); self.editionFetchedAt[targetDay] = Date()
                    self.prefetchImages(for: resolved.reading.items); self.persistFeedToDisk()
                    return fetched
                }
            }
        }
    }

    private func scheduleGenerationPoll(owner: Int) {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            for _ in 0..<45 {
                try? await Task.sleep(for: .seconds(4))
                guard let self, !Task.isCancelled, self.revision == owner, let client = self.client else { return }
                let targetDay = self.selectedDay.isEmpty ? nil : self.selectedDay
                if let edition = try? await client.todayEdition(day: targetDay) {
                    guard self.revision == owner else { return }
                    self.applyEdition(edition); self.refreshedAt = Date()
                    if !edition.reading.generating && !edition.todosGenerating { return }
                } else if let fetched = try? await client.interestReadingFeed(day: targetDay) {
                    guard self.revision == owner else { return }
                    self.applyFeed(fetched); self.refreshedAt = Date()
                    if !fetched.generating { return }
                } else { return }
            }
        }
    }

    private func prefetchImages(for list: [InterestReadingItem]) {
        guard let client, let dir = scopeDirectory else { return }
        let owner = revision, retryDelay = imageRetryDelay, imagesDir = dir.appendingPathComponent("images", isDirectory: true)
        for item in list {
            guard let filename = item.imageFile, !filename.isEmpty, !item.imageIsTitleCard else { continue }
            if let existingURL = localImageURLs[filename] {
                if visionTitleCardFlags[filename] == nil { classifyTitleCardAsync(filename: filename, fileURL: existingURL, owner: owner) }
                continue
            }
            guard inFlightImages.insert(filename).inserted else { continue }
            let fileURL = imagesDir.appendingPathComponent(filename)
            Task(priority: .utility) { @MainActor [weak self] in
                defer { if self?.revision == owner { self?.inFlightImages.remove(filename) } }
                let exists = await Task.detached(priority: .background) { FileManager.default.fileExists(atPath: fileURL.path) }.value
                guard let self, self.revision == owner else { return }
                if !exists {
                    var downloaded: Data?
                    for attempt in 0..<2 {
                        do {
                            let data = try await client.interestReadingImage(filename: filename)
                            guard self.revision == owner else { return }
                            if !data.isEmpty { downloaded = data; break }
                        } catch is CancellationError { return }
                        catch let AgentClientError.http(st, _, _, _) where [401, 403, 404].contains(st) { return }
                        catch {
                            if attempt == 0 { try? await Task.sleep(for: retryDelay); guard !Task.isCancelled, self.revision == owner else { return } }
                        }
                    }
                    guard let data = downloaded, self.revision == owner else { return }
                    let wrote = await Task.detached(priority: .background) { (try? AtomicFileIO.writeProtected(data, to: fileURL, ensureDirectory: true)) != nil }.value
                    guard wrote, self.revision == owner else { return }
                }
                await self.waitUntilVerticalScrollIdle()
                guard !Task.isCancelled, self.revision == owner else { return }
                let isTC = await Task.detached(priority: .background) { await VisionTitleCardClassifier.shared.classify(at: fileURL) }.value
                guard self.revision == owner else { return }
                self.publishCoverImageState(filename: filename, fileURL: fileURL, isTitleCard: isTC)
            }
        }
    }

    private func classifyTitleCardAsync(filename: String, fileURL: URL, owner: Int) {
        Task.detached(priority: .background) {
            let isTC = await VisionTitleCardClassifier.shared.classify(at: fileURL)
            await MainActor.run { [weak self] in guard let self, self.revision == owner else { return }; self.publishCoverImageState(filename: filename, fileURL: fileURL, isTitleCard: isTC) }
        }
    }

    nonisolated private static func loadOrClassifyTitleCard(at fileURL: URL) -> Bool {
        let flagURL = fileURL.appendingPathExtension("tc")
        if let saved = try? String(contentsOf: flagURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), saved == "1" || saved == "0" {
            return saved == "1"
        }
        let isTC = Self.detectTitleCardWithVision(at: fileURL)
        try? (isTC ? "1" : "0").write(to: flagURL, atomically: true, encoding: .utf8)
        return isTC
    }

    nonisolated private static func detectTitleCardWithVision(at url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: false, kCGImageSourceThumbnailMaxPixelSize: 512,
              ] as CFDictionary) ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else { return false }
        let req = VNRecognizeTextRequest(); req.recognitionLevel = .fast; req.usesLanguageCorrection = false
        guard (try? VNImageRequestHandler(cgImage: cgImage, options: [:]).perform([req])) != nil,
              let results = req.results, !results.isEmpty else { return false }
        return results.filter { $0.confidence >= 0.4 }.reduce(CGFloat(0)) { $0 + max(0, $1.boundingBox.width) * max(0, $1.boundingBox.height) } >= 0.03
    }

    private func mountHydratedEdition(_ primary: TodayEdition) {
        currentEdition = primary
        if !primary.day.isEmpty { selectedDay = primary.day }
        availableDays = !primary.availableDays.isEmpty ? primary.availableDays : editionSummaries.map(\.day)
        feed = primary.reading; items = primary.reading.items; todos = primary.todos; isTodosGenerating = false
        hasLoaded = !primary.reading.items.isEmpty || !primary.todos.isEmpty || (primary.briefingMarkdown?.isEmpty == false)
    }

    private func hydrateFromDisk(dir: URL) {
        hydratePendingMutations(from: dir)
        let imagesDir = dir.appendingPathComponent("images", isDirectory: true)
        if let raw = try? Data(contentsOf: dir.appendingPathComponent("today-cache.json")),
           let cache = try? JSONDecoder().decode(PersistedTodayCache.self, from: raw), !cache.editions.isEmpty {
            if !cache.editionSummaries.isEmpty { setEditionSummaries(cache.editionSummaries) }
            for rawEd in cache.editions where !rawEd.day.isEmpty {
                let resolved = overlayPendingEdition(rawEd); setCachedEdition(resolved, for: resolved.day)
                hydrateCachedImages(for: resolved.reading.items, in: imagesDir)
            }
            let primaryDay = !cache.latestDay.isEmpty ? cache.latestDay : (cache.editions.first?.day ?? "")
            if let primary = editionCache[primaryDay] ?? cache.editions.first.map(overlayPendingEdition) { mountHydratedEdition(primary); return }
        }
        if let raw = try? Data(contentsOf: dir.appendingPathComponent("today-edition.json")),
           let saved = try? JSONDecoder().decode(TodayEdition.self, from: raw) {
            let resolved = overlayPendingEdition(saved); hydrateCachedImages(for: resolved.reading.items, in: imagesDir)
            if !resolved.day.isEmpty { setCachedEdition(resolved, for: resolved.day) }
            if !resolved.editionSummaries.isEmpty { setEditionSummaries(resolved.editionSummaries) }
            mountHydratedEdition(resolved); return
        }
        guard let raw = try? Data(contentsOf: dir.appendingPathComponent("feed.json")),
              let saved = try? JSONDecoder().decode(InterestReadingFeed.self, from: raw) else { return }
        let visible = overlayPendingReading(saved.items); hydrateCachedImages(for: visible, in: imagesDir)
        feed = InterestReadingFeed(day: saved.day, status: saved.status, generatedAt: saved.generatedAt, items: visible, generating: false)
        items = visible; hasLoaded = !visible.isEmpty
    }

    private func hydratePendingMutations(from dir: URL) {
        guard let raw = try? Data(contentsOf: dir.appendingPathComponent("pending-mutations.json")),
              let env = try? JSONDecoder().decode(PendingMutationsEnvelope.self, from: raw) else { return }
        var maxSeq = max(UInt64(1), env.nextSequence)
        for todo in env.todos where (pendingTodoMutations[todo.todoId]?.sequence ?? 0) <= todo.sequence {
            pendingTodoMutations[todo.todoId] = todo; maxSeq = max(maxSeq, todo.sequence &+ 1)
        }
        for r in env.reading {
            pendingReadingFeedback[r.itemId] = r
            if r.opened { locallyOpenedIDs.insert(r.itemId) }; if r.dismissed { locallyDismissedIDs.insert(r.itemId) }
            maxSeq = max(maxSeq, r.sequence &+ 1)
        }
        mutationSequence = maxSeq; if !pendingTodoMutations.isEmpty { hasDeferredTodoSync = true }; updatePendingSyncMetrics()
    }

    private func hydrateCachedImages(for readingItems: [InterestReadingItem], in imagesDir: URL) {
        for item in readingItems {
            guard let fn = item.imageFile, !fn.isEmpty else { continue }
            let path = imagesDir.appendingPathComponent(fn)
            guard FileManager.default.fileExists(atPath: path.path) else { continue }
            localImageURLs[fn] = path
            let isTC = (try? String(contentsOf: path.appendingPathExtension("tc"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) == "1"
            publishCoverImageState(filename: fn, fileURL: path, isTitleCard: isTC)
        }
    }

    private func persistOutboxToDisk() {
        guard let dir = scopeDirectory else { return }
        let outboxURL = dir.appendingPathComponent("pending-mutations.json")
        let todosSnap = pendingTodoMutations.values.sorted { $0.sequence < $1.sequence }
        let readingSnap = pendingReadingFeedback.values.sorted { $0.sequence < $1.sequence }
        if todosSnap.isEmpty && readingSnap.isEmpty { diskQueue.async { try? FileManager.default.removeItem(at: outboxURL) }; return }
        guard let data = try? JSONEncoder().encode(PendingMutationsEnvelope(version: 1, nextSequence: mutationSequence, todos: todosSnap, reading: readingSnap)) else { return }
        diskQueue.async { try? AtomicFileIO.writeProtected(data, to: outboxURL, ensureDirectory: true) }
    }

    private func persistFeedToDisk(immediate: Bool = false) {
        guard let dir = scopeDirectory else { return }
        let owner = revision
        let snap = InterestReadingFeed(day: feed.day, status: items.isEmpty && feed.status == "ready" ? "empty" : feed.status,
                                       generatedAt: feed.generatedAt, items: items, generating: false)
        let days = availableDays.isEmpty ? (currentEdition?.availableDays ?? []) : availableDays
        let edSnap: TodayEdition? = isViewingLatestDay ? currentEdition.map { Self.copyEdition($0, reading: snap, todos: todos, todosGenerating: false, availableDays: days, editionSummaries: editionSummaries) } : nil
        var merged = editionCache; if let edSnap, !edSnap.day.isEmpty { merged[edSnap.day] = edSnap }
        let recent = merged.values.filter { !$0.day.isEmpty }.sorted { $0.day > $1.day }.prefix(Self.maxPersistedEditions).map { ed in
            Self.copyEdition(ed, reading: InterestReadingFeed(day: ed.reading.day, status: ed.reading.status, generatedAt: ed.reading.generatedAt, items: ed.reading.items, generating: false),
                             todosGenerating: false, availableDays: days.isEmpty ? ed.availableDays : days, editionSummaries: [])
        }
        let cacheSnap: PersistedTodayCache? = recent.isEmpty ? nil : PersistedTodayCache(
            version: 1, latestDay: days.first ?? edSnap?.day ?? recent.first?.day ?? "", editionSummaries: editionSummaries, editions: Array(recent))
        let writeBlock: @Sendable () -> Void = {
            let enc = JSONEncoder()
            if let d = try? enc.encode(snap) { try? AtomicFileIO.writeProtected(d, to: dir.appendingPathComponent("feed.json"), ensureDirectory: true) }
            if let edSnap, let d = try? enc.encode(edSnap) { try? AtomicFileIO.writeProtected(d, to: dir.appendingPathComponent("today-edition.json"), ensureDirectory: true) }
            if let cacheSnap, let d = try? enc.encode(cacheSnap) { try? AtomicFileIO.writeProtected(d, to: dir.appendingPathComponent("today-cache.json"), ensureDirectory: true) }
        }
        persistTask?.cancel(); persistTask = nil
        if immediate { diskQueue.async(execute: writeBlock); return }
        persistTask = Task(priority: .utility) { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, !Task.isCancelled, self.revision == owner else { return }
            self.diskQueue.async(execute: writeBlock)
        }
    }
}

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
    public private(set) var selectedDay: String = ""
    public private(set) var isLoadingEdition = false
    public private(set) var isRegeneratingBriefing = false
    public private(set) var isRefreshing = false
    public private(set) var hasLoaded = false
    public private(set) var error: String?

    /// Observable in-memory cache of loaded editions by day (`YYYY-MM-DD`) so adjacent pages update smoothly on prefetch.
    private var editionCache: [String: TodayEdition] = [:]
    /// Cached local file URLs for downloaded cover images (keyed by filename).
    private var localImageURLs: [String: URL] = [:]
    /// On-device Apple Vision OCR verdicts (true = text-heavy title card -> show Serif poster instead).
    private var visionTitleCardFlags: [String: Bool] = [:]
    private var locallyDismissedIDs: Set<String> = []
    private var locallyOpenedIDs: Set<String> = []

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
    @ObservationIgnored private var prefetchDayTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var inFlightImages: Set<String> = []
    @ObservationIgnored private let diskQueue = DispatchQueue(label: "com.momoagent.today.disk", qos: .utility)

    private static let isoDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    public var isConfigured: Bool { client != nil }
    public var isGenerating: Bool { feed.generating || feed.status == "generating" }
    public var workTodos: [TodayTodoItem] { todos.filter { $0.category == .work } }
    public var lifeTodos: [TodayTodoItem] { todos.filter { $0.category == .life } }
    public var suggestedTodos: [TodayTodoItem] { todos.filter(\.isSuggested) }
    public var confirmedTodos: [TodayTodoItem] { todos.filter { !$0.isSuggested } }
    public var lastUpdatedAt: Date? {
        if let ts = currentEdition?.updatedAt ?? currentEdition?.briefingGeneratedAt, ts > 0 {
            return Date(timeIntervalSince1970: ts)
        }
        return nil
    }
    public var day: String { selectedDay.isEmpty ? feed.day : selectedDay }

    public func cachedEdition(for day: String) -> TodayEdition? {
        if let current = currentEdition, current.day == day {
            return current
        }
        return editionCache[day]
    }
    public var isViewingLatestDay: Bool {
        guard let latest = availableDays.first, !latest.isEmpty else { return true }
        return selectedDay.isEmpty || selectedDay == latest
    }
    public var canStepOlder: Bool {
        guard let idx = currentDayIndex else { return false }
        return idx + 1 < availableDays.count
    }
    public var canStepNewer: Bool {
        guard let idx = currentDayIndex else { return false }
        return idx > 0
    }
    private var currentDayIndex: Int? {
        let active = selectedDay.isEmpty ? availableDays.first : selectedDay
        guard let active else { return nil }
        return availableDays.firstIndex(of: active)
    }

    public init(directory: URL) {
        self.baseDirectory = directory
    }

    public func configure(client: AgentClient, scope: String) {
        self.client = client
        revision += 1
        refreshTask?.cancel(); refreshTask = nil
        isRefreshing = false
        isTodosGenerating = false
        isLoadingEdition = false
        isRegeneratingBriefing = false
        pollTask?.cancel(); pollTask = nil
        for task in prefetchDayTasks.values { task.cancel() }
        prefetchDayTasks.removeAll()
        inFlightImages.removeAll()
        guard self.scope != scope else { return }
        persistTask?.cancel(); persistTask = nil
        editionFetchedAt.removeAll()
        self.scope = scope

        let scopeHash = SHA256.hash(data: Data(scope.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        let dir = baseDirectory.appendingPathComponent(scopeHash, isDirectory: true)
        self.scopeDirectory = dir
        let imagesDir = dir.appendingPathComponent("images", isDirectory: true)
        diskQueue.async {
            try? FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        }

        feed = .empty
        items = []
        todos = []
        isTodosGenerating = false
        currentEdition = nil
        availableDays = []
        editionSummaries = []
        selectedDay = ""
        editionCache = [:]
        isLoadingEdition = false
        isRegeneratingBriefing = false
        localImageURLs = [:]
        visionTitleCardFlags = [:]
        locallyDismissedIDs = []
        locallyOpenedIDs = []
        hasLoaded = false
        error = nil
        refreshedAt = .distantPast

        hydrateFromDisk(dir: dir)
    }

    public func invalidate() {
        revision += 1
        refreshTask?.cancel(); refreshTask = nil
        isRefreshing = false
        isTodosGenerating = false
        isLoadingEdition = false
        isRegeneratingBriefing = false
        pollTask?.cancel(); pollTask = nil
        persistTask?.cancel(); persistTask = nil
        for task in prefetchDayTasks.values { task.cancel() }
        prefetchDayTasks.removeAll()
        inFlightImages.removeAll()
        editionFetchedAt.removeAll()
        client = nil
        refreshedAt = .distantPast
    }

    /// Returns a verified non-title-card local cover image URL when ready; nil triggers the editorial Serif poster.
    /// Pure O(1) in-memory lookup (zero FileManager syscalls on MainActor during SwiftUI body evaluation).
    public func coverImageURL(for item: InterestReadingItem) -> URL? {
        guard let filename = item.imageFile, !filename.isEmpty, !item.imageIsTitleCard else { return nil }
        if visionTitleCardFlags[filename] == true { return nil }
        return localImageURLs[filename]
    }

    public func refresh(minimumInterval: TimeInterval = 0) async {
        if let existing = refreshTask {
            await existing.value
            return
        }
        guard let client,
              Date().timeIntervalSince(refreshedAt) >= minimumInterval else { return }
        let owner = revision
        isRefreshing = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.revision == owner {
                    self.isRefreshing = false
                    self.refreshTask = nil
                }
            }
            do {
                let targetDay = self.selectedDay.isEmpty ? nil : self.selectedDay
                do {
                    let edition = try await client.todayEdition(day: targetDay)
                    guard self.revision == owner else { return }
                    self.applyEdition(edition)
                    self.refreshedAt = Date()
                    self.error = nil
                    if edition.reading.generating || edition.todosGenerating {
                        self.scheduleGenerationPoll(owner: owner)
                    }
                    if let summaries = try? await client.todayEditions(limit: 30), self.revision == owner {
                        self.editionSummaries = summaries
                        if !summaries.isEmpty {
                            self.availableDays = summaries.map(\.day)
                        }
                    }
                } catch AgentClientError.http(404, _, _, _) {
                    // Older gateway build: gracefully fall back to /momo/v1/briefing/reading
                    let fetched = try await client.interestReadingFeed()
                    guard self.revision == owner else { return }
                    self.applyFeed(fetched)
                    self.refreshedAt = Date()
                    self.error = nil
                    if fetched.generating {
                        self.scheduleGenerationPoll(owner: owner)
                    }
                }
            } catch {
                guard self.revision == owner else { return }
                if case AgentClientError.http(404, _, _, _) = error {
                    self.hasLoaded = true
                    return
                }
                self.error = error.localizedDescription
            }
        }
        refreshTask = task
        await task.value
    }

    public func selectDay(_ day: String) async {
        let trimmed = day.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        selectedDay = trimmed
        let hadCached = editionCache[trimmed] != nil
        if let cached = editionCache[trimmed] {
            applyEdition(cached, persist: false)
        }
        guard let client else { return }
        let isLatest = availableDays.first == nil || availableDays.first == trimmed
        if hadCached && !isLatest,
           let fetchedAt = editionFetchedAt[trimmed],
           Date().timeIntervalSince(fetchedAt) < 120 {
            prefetchAdjacentDays(around: trimmed)
            return
        }
        let owner = revision
        if !hadCached {
            isLoadingEdition = true
        }
        defer { if revision == owner { isLoadingEdition = false } }
        do {
            let fetched = try await client.todayEdition(day: trimmed)
            guard revision == owner, selectedDay == trimmed else { return }
            editionFetchedAt[trimmed] = Date()
            applyEdition(fetched)
            error = nil
            if fetched.reading.generating || fetched.todosGenerating {
                scheduleGenerationPoll(owner: owner)
            }
        } catch {
            guard revision == owner else { return }
            if !hadCached {
                self.error = error.localizedDescription
            }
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
        let owner = revision
        isRegeneratingBriefing = true
        error = nil
        defer { if revision == owner { isRegeneratingBriefing = false } }
        do {
            try await client.regenerateBriefing(silent: true)
            guard revision == owner else { return }
            selectedDay = ""
            refreshedAt = .distantPast
            let edition = try await client.todayEdition(day: nil)
            guard revision == owner else { return }
            applyEdition(edition)
            if edition.reading.generating || edition.todosGenerating {
                scheduleGenerationPoll(owner: owner)
            }
            if let summaries = try? await client.todayEditions(limit: 30), revision == owner {
                editionSummaries = summaries
                if !summaries.isEmpty { availableDays = summaries.map(\.day) }
            }
        } catch {
            guard revision == owner else { return }
            self.error = error.localizedDescription
        }
    }

    public func triggerServerRefresh() async {
        guard let client else { return }
        let owner = revision
        isRefreshing = true
        error = nil
        defer { if revision == owner { isRefreshing = false } }
        do {
            let targetDay = selectedDay.isEmpty ? nil : selectedDay
            let updated = try await client.refreshInterestReading(day: targetDay, wait: false)
            guard revision == owner else { return }
            applyFeed(updated)
            refreshedAt = Date()
            if updated.generating {
                scheduleGenerationPoll(owner: owner)
            }
        } catch {
            guard revision == owner else { return }
            self.error = error.localizedDescription
        }
    }

    public func markOpened(_ item: InterestReadingItem) {
        locallyOpenedIDs.insert(item.id)
        if let idx = items.firstIndex(where: { $0.id == item.id }) {
            items[idx].opened = true
        }
        persistFeedToDisk()
        guard let client else { return }
        Task {
            try? await client.recordInterestReadingFeedback(item: item, action: .opened)
        }
    }

    public func dismiss(_ item: InterestReadingItem) {
        locallyDismissedIDs.insert(item.id)
        items.removeAll { $0.id == item.id }
        persistFeedToDisk()
        guard let client else { return }
        Task {
            try? await client.recordInterestReadingFeedback(item: item, action: .dismissed)
        }
    }

    // MARK: - Work & Life Todo Mutations

    public func confirmTodo(_ item: TodayTodoItem) {
        if let idx = todos.firstIndex(where: { $0.id == item.id }) {
            todos[idx].status = .confirmed
            sortTodosInPlace()
            syncCurrentEditionTodos()
            persistFeedToDisk()
        }
        guard let client else { return }
        let owner = revision
        let targetDay = item.day.isEmpty ? day : item.day
        Task {
            do {
                let updated = try await client.confirmTodayTodo(day: targetDay, id: item.id)
                guard self.revision == owner else { return }
                if let idx = self.todos.firstIndex(where: { $0.id == updated.id }) {
                    self.todos[idx] = updated
                    self.sortTodosInPlace()
                    self.syncCurrentEditionTodos()
                    self.persistFeedToDisk()
                }
            } catch {
                guard self.revision == owner else { return }
                self.error = error.localizedDescription
            }
        }
    }

    public func delegateTodo(_ item: TodayTodoItem) {
        if let idx = todos.firstIndex(where: { $0.id == item.id }) {
            todos[idx].status = .confirmed
            sortTodosInPlace()
            syncCurrentEditionTodos()
            persistFeedToDisk()
        }
        guard let client else { return }
        let owner = revision
        let targetDay = item.day.isEmpty ? day : item.day
        Task {
            do {
                let updated = try await client.delegateTodayTodo(day: targetDay, id: item.id)
                guard self.revision == owner else { return }
                if let idx = self.todos.firstIndex(where: { $0.id == updated.id }) {
                    self.todos[idx] = updated
                    self.sortTodosInPlace()
                    self.syncCurrentEditionTodos()
                    self.persistFeedToDisk()
                }
            } catch {
                guard self.revision == owner else { return }
                // Fallback gracefully on older servers without /delegate
                _ = try? await client.confirmTodayTodo(day: targetDay, id: item.id)
            }
        }
    }

    public func toggleTodo(_ item: TodayTodoItem) {
        let nextCompleted = !item.completed
        if let idx = todos.firstIndex(where: { $0.id == item.id }) {
            todos[idx].completed = nextCompleted
            if nextCompleted {
                todos[idx].status = .confirmed
            }
            sortTodosInPlace()
            syncCurrentEditionTodos()
            persistFeedToDisk()
        }
        guard let client else { return }
        let owner = revision
        Task {
            do {
                let updated = try await client.toggleTodayTodo(day: item.day.isEmpty ? self.day : item.day, id: item.id, completed: nextCompleted)
                guard self.revision == owner else { return }
                if let idx = self.todos.firstIndex(where: { $0.id == updated.id }) {
                    self.todos[idx] = updated
                    self.sortTodosInPlace()
                    self.syncCurrentEditionTodos()
                    self.persistFeedToDisk()
                }
            } catch {
                guard self.revision == owner else { return }
                self.error = error.localizedDescription
            }
        }
    }

    public func addTodo(category: TodayTodoCategory, title: String, detail: String = "", due: String = "") async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let activeDay = day.isEmpty ? Self.todayISOString() : day
        let tempID = "td_tmp_\(UUID().uuidString.prefix(8))"
        let optimistic = TodayTodoItem(
            id: tempID,
            day: activeDay,
            category: category,
            title: trimmed,
            detail: detail.trimmingCharacters(in: .whitespacesAndNewlines),
            due: due.trimmingCharacters(in: .whitespacesAndNewlines),
            source: "手动添加",
            status: .confirmed,
            completed: false,
            origin: "manual"
        )
        todos.append(optimistic)
        sortTodosInPlace()
        syncCurrentEditionTodos()
        persistFeedToDisk()

        guard let client else { return }
        let owner = revision
        do {
            let created = try await client.addTodayTodo(
                day: activeDay,
                category: category,
                title: trimmed,
                detail: optimistic.detail,
                due: optimistic.due
            )
            guard revision == owner else { return }
            if let idx = todos.firstIndex(where: { $0.id == tempID }) {
                todos[idx] = created
            } else {
                todos.append(created)
            }
            sortTodosInPlace()
            syncCurrentEditionTodos()
            persistFeedToDisk()
        } catch {
            guard revision == owner else { return }
            todos.removeAll { $0.id == tempID }
            syncCurrentEditionTodos()
            self.error = error.localizedDescription
        }
    }

    public func dismissTodo(_ item: TodayTodoItem) {
        todos.removeAll { $0.id == item.id }
        syncCurrentEditionTodos()
        persistFeedToDisk()
        guard let client else { return }
        let targetDay = item.day.isEmpty ? day : item.day
        Task {
            try? await client.dismissTodayTodo(day: targetDay, id: item.id)
        }
    }

    public func refreshTodos() async {
        guard let client else { return }
        let owner = revision
        isTodosGenerating = true
        error = nil
        do {
            let targetDay = selectedDay.isEmpty ? nil : selectedDay
            let result = try await client.refreshTodayTodos(day: targetDay, wait: false)
            guard revision == owner else { return }
            todos = result.todos
            sortTodosInPlace()
            isTodosGenerating = result.generating
            syncCurrentEditionTodos()
            persistFeedToDisk()
            if result.generating {
                scheduleGenerationPoll(owner: owner)
            }
        } catch {
            guard revision == owner else { return }
            isTodosGenerating = false
            self.error = error.localizedDescription
        }
    }

    private func sortTodosInPlace() {
        // Stable partition: keep active items ahead of completed items without jumping rows on delegation.
        todos.sort { lhs, rhs in
            if lhs.completed != rhs.completed {
                return !lhs.completed && rhs.completed
            }
            if lhs.category != rhs.category {
                return lhs.category == .work
            }
            return false
        }
    }

    private func syncCurrentEditionTodos() {
        guard let cur = currentEdition else { return }
        let updated = TodayEdition(
            day: cur.day,
            briefingMarkdown: cur.briefingMarkdown,
            briefingGeneratedAt: cur.briefingGeneratedAt,
            todosUpdatedAt: cur.todosUpdatedAt,
            updatedAt: cur.updatedAt,
            reading: cur.reading,
            todos: todos,
            todosGenerating: isTodosGenerating,
            availableDays: cur.availableDays
        )
        currentEdition = updated
        if !updated.day.isEmpty {
            editionCache[updated.day] = updated
        }
    }

    private static func todayISOString() -> String {
        isoDayFormatter.string(from: Date())
    }

    // MARK: - Private helpers

    private func applyEdition(_ edition: TodayEdition, persist: Bool = true) {
        currentEdition = edition
        todos = edition.todos
        sortTodosInPlace()
        isTodosGenerating = edition.todosGenerating
        if !edition.day.isEmpty {
            editionCache[edition.day] = edition
            editionFetchedAt[edition.day] = Date()
            if selectedDay.isEmpty {
                selectedDay = edition.day
            }
        }
        if !edition.availableDays.isEmpty {
            availableDays = edition.availableDays
        } else if !edition.day.isEmpty, !availableDays.contains(edition.day) {
            availableDays = [edition.day]
        }
        applyFeed(edition.reading, persist: persist)
        if !edition.day.isEmpty {
            prefetchAdjacentDays(around: edition.day)
        }
    }

    private func applyFeed(_ next: InterestReadingFeed, persist: Bool = true) {
        feed = next
        hasLoaded = true
        let visible = next.items
            .filter { !locallyDismissedIDs.contains($0.id) }
            .map { item -> InterestReadingItem in
                var copy = item
                if locallyOpenedIDs.contains(copy.id) {
                    copy.opened = true
                }
                return copy
            }
        items = visible
        if let cur = currentEdition, cur.day == next.day || cur.day.isEmpty {
            let updatedEdition = TodayEdition(
                day: cur.day.isEmpty ? next.day : cur.day,
                briefingMarkdown: cur.briefingMarkdown,
                briefingGeneratedAt: cur.briefingGeneratedAt,
                todosUpdatedAt: cur.todosUpdatedAt,
                updatedAt: cur.updatedAt,
                reading: next,
                todos: cur.todos,
                todosGenerating: isTodosGenerating,
                availableDays: cur.availableDays
            )
            currentEdition = updatedEdition
            if !updatedEdition.day.isEmpty {
                editionCache[updatedEdition.day] = updatedEdition
            }
        }
        if persist {
            persistFeedToDisk()
        }
        prefetchImages(for: visible)
    }

    /// Quietly warms the immediate neighbor editions (yesterday / next day) so horizontal day swiping is instant.
    private func prefetchAdjacentDays(around centerDay: String) {
        guard let client, let idx = availableDays.firstIndex(of: centerDay) else { return }
        let owner = revision
        var candidates: [String] = []
        if idx + 1 < availableDays.count { candidates.append(availableDays[idx + 1]) }
        if idx - 1 >= 0 { candidates.append(availableDays[idx - 1]) }
        for targetDay in candidates {
            if editionCache[targetDay] != nil || prefetchDayTasks[targetDay] != nil {
                continue
            }
            prefetchDayTasks[targetDay] = Task(priority: .utility) { @MainActor [weak self] in
                defer { self?.prefetchDayTasks.removeValue(forKey: targetDay) }
                guard let self, self.revision == owner else { return }
                guard let fetched = try? await client.todayEdition(day: targetDay),
                      self.revision == owner else { return }
                self.editionCache[targetDay] = fetched
                self.editionFetchedAt[targetDay] = Date()
                self.prefetchImages(for: fetched.reading.items)
            }
        }
    }

    private func scheduleGenerationPoll(owner: Int) {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            for _ in 0..<45 {
                try? await Task.sleep(for: .seconds(4))
                guard let self, !Task.isCancelled, self.revision == owner, let client = self.client else { return }
                do {
                    let targetDay = self.selectedDay.isEmpty ? nil : self.selectedDay
                    if let edition = try? await client.todayEdition(day: targetDay) {
                        guard self.revision == owner else { return }
                        self.applyEdition(edition)
                        self.refreshedAt = Date()
                        if !edition.reading.generating && !edition.todosGenerating {
                            return
                        }
                    } else {
                        let fetched = try await client.interestReadingFeed(day: targetDay)
                        guard self.revision == owner else { return }
                        self.applyFeed(fetched)
                        self.refreshedAt = Date()
                        if !fetched.generating {
                            return
                        }
                    }
                } catch {
                    return
                }
            }
        }
    }

    private func prefetchImages(for list: [InterestReadingItem]) {
        guard let client, let dir = scopeDirectory else { return }
        let owner = revision
        let imagesDir = dir.appendingPathComponent("images", isDirectory: true)
        for item in list {
            guard let filename = item.imageFile, !filename.isEmpty, !item.imageIsTitleCard else { continue }
            if let existingURL = localImageURLs[filename] {
                if visionTitleCardFlags[filename] == nil {
                    classifyTitleCardAsync(filename: filename, fileURL: existingURL, owner: owner)
                }
                continue
            }
            guard !inFlightImages.contains(filename) else { continue }
            inFlightImages.insert(filename)
            let fileURL = imagesDir.appendingPathComponent(filename)
            Task(priority: .utility) { @MainActor [weak self] in
                defer { self?.inFlightImages.remove(filename) }
                let existsOnDisk = await Task.detached(priority: .utility) {
                    FileManager.default.fileExists(atPath: fileURL.path)
                }.value
                guard let self, self.revision == owner else { return }
                if existsOnDisk {
                    self.localImageURLs[filename] = fileURL
                    if self.visionTitleCardFlags[filename] == nil {
                        self.classifyTitleCardAsync(filename: filename, fileURL: fileURL, owner: owner)
                    }
                    return
                }
                do {
                    let data = try await client.interestReadingImage(filename: filename)
                    guard self.revision == owner, !data.isEmpty else { return }
                    try await Task.detached(priority: .utility) {
                        try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
                        try data.write(to: fileURL, options: .atomic)
                    }.value
                    guard self.revision == owner else { return }
                    self.localImageURLs[filename] = fileURL
                    self.classifyTitleCardAsync(filename: filename, fileURL: fileURL, owner: owner)
                } catch {
                    // Leave nil so card renders editorial Serif poster cleanly.
                }
            }
        }
    }

    private func classifyTitleCardAsync(filename: String, fileURL: URL, owner: Int) {
        let flagURL = fileURL.appendingPathExtension("tc")
        Task.detached(priority: .utility) {
            let isTitleCard: Bool
            if let saved = try? String(contentsOf: flagURL, encoding: .utf8) {
                isTitleCard = (saved.trimmingCharacters(in: .whitespacesAndNewlines) == "1")
            } else {
                isTitleCard = Self.detectTitleCardWithVision(at: fileURL)
                try? (isTitleCard ? "1" : "0").write(to: flagURL, atomically: true, encoding: .utf8)
            }
            await MainActor.run { [weak self] in
                guard let self, self.revision == owner else { return }
                self.visionTitleCardFlags[filename] = isTitleCard
            }
        }
    }

    /// Dayflow-grade Vision OCR title-card detector: images whose recognized text covers >= 3% of
    /// image area are auto-generated text share cards; preferring the native Serif poster looks much cleaner.
    nonisolated private static func detectTitleCardWithVision(at url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return false
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return false
        }
        guard let observations = request.results, !observations.isEmpty else {
            return false
        }
        var totalArea: CGFloat = 0
        for obs in observations where obs.confidence >= 0.4 {
            let box = obs.boundingBox
            totalArea += max(0, box.width) * max(0, box.height)
        }
        return totalArea >= 0.03
    }

    private func hydrateFromDisk(dir: URL) {
        let imagesDir = dir.appendingPathComponent("images", isDirectory: true)
        let editionURL = dir.appendingPathComponent("today-edition.json")
        if let rawEd = try? Data(contentsOf: editionURL),
           let savedEd = try? JSONDecoder().decode(TodayEdition.self, from: rawEd) {
            hydrateCachedImages(for: savedEd.reading.items, in: imagesDir)
            currentEdition = savedEd
            if !savedEd.day.isEmpty {
                selectedDay = savedEd.day
                editionCache[savedEd.day] = savedEd
            }
            availableDays = savedEd.availableDays
            feed = savedEd.reading
            items = savedEd.reading.items
            todos = savedEd.todos
            isTodosGenerating = false
            hasLoaded = !savedEd.reading.items.isEmpty || !savedEd.todos.isEmpty || (savedEd.briefingMarkdown?.isEmpty == false)
            return
        }
        let feedURL = dir.appendingPathComponent("feed.json")
        guard let raw = try? Data(contentsOf: feedURL),
              let saved = try? JSONDecoder().decode(InterestReadingFeed.self, from: raw) else {
            return
        }
        hydrateCachedImages(for: saved.items, in: imagesDir)
        feed = saved
        items = saved.items
        hasLoaded = !saved.items.isEmpty
    }

    private func hydrateCachedImages(for readingItems: [InterestReadingItem], in imagesDir: URL) {
        for item in readingItems {
            guard let fn = item.imageFile, !fn.isEmpty else { continue }
            let path = imagesDir.appendingPathComponent(fn)
            if FileManager.default.fileExists(atPath: path.path) {
                localImageURLs[fn] = path
                let flagPath = path.appendingPathExtension("tc")
                if let savedFlag = try? String(contentsOf: flagPath, encoding: .utf8) {
                    visionTitleCardFlags[fn] = (savedFlag.trimmingCharacters(in: .whitespacesAndNewlines) == "1")
                }
            }
        }
    }

    private func persistFeedToDisk() {
        guard let dir = scopeDirectory else { return }
        let owner = revision
        let snapshot = InterestReadingFeed(
            day: feed.day,
            status: items.isEmpty && feed.status == "ready" ? "empty" : feed.status,
            generatedAt: feed.generatedAt,
            items: items,
            generating: false
        )
        let editionSnap: TodayEdition? = {
            guard isViewingLatestDay, let cur = currentEdition else { return nil }
            return TodayEdition(
                day: cur.day,
                briefingMarkdown: cur.briefingMarkdown,
                briefingGeneratedAt: cur.briefingGeneratedAt,
                todosUpdatedAt: cur.todosUpdatedAt,
                updatedAt: cur.updatedAt,
                reading: snapshot,
                todos: todos,
                todosGenerating: false,
                availableDays: availableDays.isEmpty ? cur.availableDays : availableDays
            )
        }()
        let queue = diskQueue
        persistTask?.cancel()
        persistTask = Task(priority: .utility) { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, !Task.isCancelled, self.revision == owner else { return }
            queue.async {
                let encoder = JSONEncoder()
                let feedURL = dir.appendingPathComponent("feed.json")
                if let data = try? encoder.encode(snapshot) {
                    try? data.write(to: feedURL, options: .atomic)
                }
                if let editionSnap {
                    let editionURL = dir.appendingPathComponent("today-edition.json")
                    if let data = try? encoder.encode(editionSnap) {
                        try? data.write(to: editionURL, options: .atomic)
                    }
                }
            }
        }
    }
}

import CryptoKit
import Foundation
import ImageIO
import Observation
import Vision

@MainActor @Observable
public final class InterestReadingStore {
    public private(set) var feed: InterestReadingFeed = .empty
    public private(set) var items: [InterestReadingItem] = []
    public private(set) var isRefreshing = false
    public private(set) var hasLoaded = false
    public private(set) var error: String?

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
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var inFlightImages: Set<String> = []

    public var isConfigured: Bool { client != nil }
    public var isGenerating: Bool { feed.generating || feed.status == "generating" }
    public var day: String { feed.day }

    public init(directory: URL) {
        self.baseDirectory = directory
    }

    public func configure(client: AgentClient, scope: String) {
        self.client = client
        guard self.scope != scope else { return }
        revision += 1
        refreshTask?.cancel(); refreshTask = nil
        pollTask?.cancel(); pollTask = nil
        inFlightImages.removeAll()
        self.scope = scope

        let scopeHash = SHA256.hash(data: Data(scope.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        let dir = baseDirectory.appendingPathComponent(scopeHash, isDirectory: true)
        self.scopeDirectory = dir
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("images", isDirectory: true), withIntermediateDirectories: true)

        feed = .empty
        items = []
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
        pollTask?.cancel(); pollTask = nil
        inFlightImages.removeAll()
        client = nil
        refreshedAt = .distantPast
    }

    /// Returns a verified non-title-card local cover image URL when ready; nil triggers the editorial Serif poster.
    public func coverImageURL(for item: InterestReadingItem) -> URL? {
        guard let filename = item.imageFile, !filename.isEmpty, !item.imageIsTitleCard else { return nil }
        if visionTitleCardFlags[filename] == true { return nil }
        guard let url = localImageURLs[filename], FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return url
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
                let fetched = try await client.interestReadingFeed()
                guard self.revision == owner else { return }
                self.applyFeed(fetched)
                self.refreshedAt = Date()
                self.error = nil
                if fetched.generating {
                    self.scheduleGenerationPoll(owner: owner)
                }
            } catch {
                guard self.revision == owner else { return }
                if case AgentClientError.http(404, _, _, _) = error {
                    // Older gateway build without reading endpoint: degrade silently.
                    self.hasLoaded = true
                    return
                }
                self.error = error.localizedDescription
            }
        }
        refreshTask = task
        await task.value
    }

    public func triggerServerRefresh() async {
        guard let client else { return }
        let owner = revision
        isRefreshing = true
        error = nil
        defer { if revision == owner { isRefreshing = false } }
        do {
            let updated = try await client.refreshInterestReading(wait: false)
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

    // MARK: - Private helpers

    private func applyFeed(_ next: InterestReadingFeed) {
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
        persistFeedToDisk()
        prefetchImages(for: visible)
    }

    private func scheduleGenerationPoll(owner: Int) {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            for _ in 0..<45 {
                try? await Task.sleep(for: .seconds(4))
                guard let self, !Task.isCancelled, self.revision == owner, let client = self.client else { return }
                do {
                    let fetched = try await client.interestReadingFeed()
                    guard self.revision == owner else { return }
                    self.applyFeed(fetched)
                    self.refreshedAt = Date()
                    if !fetched.generating {
                        return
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
            let fileURL = imagesDir.appendingPathComponent(filename)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                localImageURLs[filename] = fileURL
                if visionTitleCardFlags[filename] == nil {
                    classifyTitleCardAsync(filename: filename, fileURL: fileURL, owner: owner)
                }
                continue
            }
            guard !inFlightImages.contains(filename) else { continue }
            inFlightImages.insert(filename)
            Task { @MainActor [weak self] in
                defer { self?.inFlightImages.remove(filename) }
                do {
                    let data = try await client.interestReadingImage(filename: filename)
                    guard let self, self.revision == owner, !data.isEmpty else { return }
                    try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
                    try data.write(to: fileURL, options: .atomic)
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
        if let saved = try? String(contentsOf: flagURL, encoding: .utf8) {
            visionTitleCardFlags[filename] = (saved.trimmingCharacters(in: .whitespacesAndNewlines) == "1")
            return
        }
        Task.detached(priority: .utility) {
            let isTitleCard = Self.detectTitleCardWithVision(at: fileURL)
            try? (isTitleCard ? "1" : "0").write(to: flagURL, atomically: true, encoding: .utf8)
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
        let feedURL = dir.appendingPathComponent("feed.json")
        guard let raw = try? Data(contentsOf: feedURL),
              let saved = try? JSONDecoder().decode(InterestReadingFeed.self, from: raw) else {
            return
        }
        let imagesDir = dir.appendingPathComponent("images", isDirectory: true)
        for item in saved.items {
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
        feed = saved
        items = saved.items
        hasLoaded = !saved.items.isEmpty
    }

    private func persistFeedToDisk() {
        guard let dir = scopeDirectory else { return }
        let snapshot = InterestReadingFeed(
            day: feed.day,
            status: items.isEmpty && feed.status == "ready" ? "empty" : feed.status,
            generatedAt: feed.generatedAt,
            items: items,
            generating: false
        )
        let feedURL = dir.appendingPathComponent("feed.json")
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: feedURL, options: .atomic)
        }
    }
}

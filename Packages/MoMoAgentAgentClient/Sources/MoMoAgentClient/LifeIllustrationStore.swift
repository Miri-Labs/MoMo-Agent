import Foundation
import Observation

@MainActor @Observable
public final class LifeIllustrationStore {
    public private(set) var settings = LifeIllustrationSettings()
    public private(set) var hasLoadedSettings = false
    public private(set) var error: String?
    public private(set) var isRefreshing = false
    public var isConfigured: Bool { client != nil }
    public var items: [LifeIllustration] { cachedItems }
    public private(set) var readyItems: [LifeIllustration] = []
    public private(set) var readyItemsByDay: [String: [LifeIllustration]] = [:]
    private var cachedItems: [LifeIllustration] = []
    @ObservationIgnored private var cachedItemIDs: Set<String> = []
    private var assetURLs: [String: URL] = [:]
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private var cache: LifeIllustrationCache?
    @ObservationIgnored private var client: AgentClient?
    @ObservationIgnored private var scope: String?
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var hydrateTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var refreshedAt = Date.distantPast
    @ObservationIgnored private var mutating = false
    @ObservationIgnored private var synchronizationFailure: Error?
    @ObservationIgnored public var onAuthenticationRequired: ((Error) -> Void)?
    @ObservationIgnored public var onLinkFailure: ((Error) -> Void)?

    public init(directory: URL) { self.directory = directory }

    public func configure(client: AgentClient, scope: String) {
        self.client = client; revision += 1; refreshTask?.cancel(); refreshTask = nil; isRefreshing = false
        if self.scope == scope {
            if hydrateTask != nil, let existing = cache { startHydration(cache: existing) }
            return
        }
        hydrateTask?.cancel(); hydrateTask = nil; self.scope = scope
        let nextCache = LifeIllustrationCache(directory: directory.appendingPathComponent(LifeIllustrationCache.digest(Data(scope.utf8))))
        self.cache = nextCache
        settings = LifeIllustrationSettings(); hasLoadedSettings = false; cachedItems = []; cachedItemIDs = []
        assetURLs = [:]; readyItems = []; readyItemsByDay = [:]; refreshedAt = .distantPast; error = nil; synchronizationFailure = nil
        startHydration(cache: nextCache)
    }

    private func startHydration(cache: LifeIllustrationCache) {
        hydrateTask?.cancel(); let rev = revision
        hydrateTask = Task { [weak self] in await self?.hydrateCachedIllustrations(cache: cache, revision: rev) }
    }

    public func waitForCacheHydration() async { await hydrateTask?.value }
    public func requestRefresh(minimumInterval: TimeInterval = 0) { Task { @MainActor [weak self] in await self?.refresh(minimumInterval: minimumInterval) } }

    private func hydrateCachedIllustrations(cache: LifeIllustrationCache, revision: Int) async {
        defer { if self.revision == revision { self.hydrateTask = nil } }
        guard let snapshot = try? await cache.load(), self.revision == revision, !self.hasLoadedSettings,
              let cachedURLs = try? await cache.existingAssetURLs(for: Array(snapshot.items.values)),
              self.revision == revision, !self.hasLoadedSettings else { return }
        let next = snapshot.lastVerifiedSettings ?? LifeIllustrationSettings()
        if self.settings != next { self.settings = next }
        if self.assetURLs != cachedURLs { self.assetURLs = cachedURLs }
        publish(snapshot)
    }

    public func imageURL(for item: LifeIllustration, thumbnail: Bool = true) -> URL? {
        cachedItemIDs.contains(item.id) ? assetURLs[thumbnail ? item.thumbnailSha256 : item.assetSha256] : nil
    }
    public func readyItems(forDay dayKey: String) -> [LifeIllustration] { readyItemsByDay[dayKey] ?? [] }

    private var pollingInterval: Duration { (!hasLoadedSettings || (settings.enabled && settings.pendingCount > 0)) ? .seconds(15) : .seconds(60) }

    public func startPolling() {
        guard polling == nil else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                do { try await Task.sleep(for: self?.pollingInterval ?? .seconds(60)) } catch { return }
            }
        }
    }

    public func stopPolling() { polling?.cancel(); polling = nil }
    public func cancelSynchronization() { refreshTask?.cancel() }

    public func resetForMigration() {
        stopPolling()
        revision += 1
        hydrateTask?.cancel(); hydrateTask = nil
        refreshTask?.cancel(); refreshTask = nil
        isRefreshing = false
        client = nil; scope = nil; cache = nil
        settings = LifeIllustrationSettings(); hasLoadedSettings = false
        cachedItems = []; cachedItemIDs = []; assetURLs = [:]; readyItems = []; readyItemsByDay = [:]
        refreshedAt = .distantPast; error = nil; synchronizationFailure = nil
    }

    public func synchronize() async throws {
        guard !mutating, isConfigured else { throw LifeIllustrationError.unavailable }
        let owner = revision; await refresh(); try checkCurrent(owner)
        if let synchronizationFailure { throw synchronizationFailure }
        guard hasLoadedSettings, !mutating else { throw LifeIllustrationError.unavailable }
    }

    public func invalidateSupport() {
        settings.supported = false; hasLoadedSettings = false; refreshedAt = .distantPast; revision += 1
        hydrateTask?.cancel(); hydrateTask = nil; refreshTask?.cancel(); refreshTask = nil; isRefreshing = false
        let c = cache; Task { try? await c?.saveSettings(nil) }
    }

    public func refresh(minimumInterval: TimeInterval = 0) async {
        if let hydrateTask { await hydrateTask.value }
        if let existingTask = refreshTask { await existingTask.value; return }
        guard !mutating, let client, let cache, Date().timeIntervalSince(refreshedAt) >= minimumInterval else { return }
        let rev = revision; isRefreshing = true; synchronizationFailure = nil
        let task = Task { [weak self] in
            guard let self else { return }
            defer { if self.revision == rev { self.isRefreshing = false; self.refreshTask = nil } }
            do {
                let s = try await client.lifeIllustrationSettings(); try checkCurrent(rev)
                guard LifeIllustrationSettings.allowedIntervals.contains(s.intervalHours) else { throw LifeIllustrationError.invalidInterval }
                try? await cache.saveSettings(s); try checkCurrent(rev)
                if self.settings != s { self.settings = s }; if !self.hasLoadedSettings { self.hasLoadedSettings = true }
                refreshedAt = Date()
                var snapshot = try await cache.load()
                if cachedItems.isEmpty, !snapshot.items.isEmpty {
                    let cachedURLs = try await cache.existingAssetURLs(for: Array(snapshot.items.values)); try checkCurrent(rev)
                    if assetURLs != cachedURLs { assetURLs = cachedURLs }; publish(snapshot)
                }
                var cursor = snapshot.cursor, pageSize = 100, seen = Set<String>(), latest: [String: LifeIllustrationChange] = [:]
                repeat {
                    try checkCurrent(rev)
                    let page: LifeIllustrationManifest
                    do { page = try await client.lifeIllustrationManifest(cursor: cursor, limit: pageSize) }
                    catch AgentClientError.responseTooLarge where pageSize > 1 { pageSize = max(1, pageSize / 4); continue }
                    try checkCurrent(rev)
                    guard let prev = Int64(cursor), let next = Int64(page.nextCursor), next >= prev,
                          !page.hasMore || (next > prev && seen.insert(page.nextCursor).inserted) else { throw LifeIllustrationError.invalidPagination }
                    for change in page.items {
                        if case .illustration(let item) = change { try item.validate() }
                        latest[change.id] = change
                    }
                    cursor = page.nextCursor; if !page.hasMore { break }
                } while true

                let changes = latest.keys.sorted().compactMap { latest[$0] }
                let tombstones = changes.filter { if case .tombstone = $0 { true } else { false } }
                let illustrations: [LifeIllustration] = changes.compactMap {
                    if case .illustration(let i) = $0 { return i }
                    return nil
                }.sorted { $0.windowStart == $1.windowStart ? $0.id < $1.id : $0.windowStart > $1.windowStart }
                let protected = Set(illustrations.flatMap { [$0.assetSha256, $0.thumbnailSha256] })
                if !tombstones.isEmpty {
                    snapshot = try await cache.apply(tombstones, keepHashes: protected); try checkCurrent(rev)
                    publish(snapshot); pruneAssetURLs()
                }
                var metadataOnly: [LifeIllustrationChange] = [], transfers: [LifeIllustration] = []
                for item in illustrations {
                    let hashes: Set<String> = [item.thumbnailSha256, item.assetSha256]
                    if hashes.isSubset(of: assetURLs.keys), await cache.allVerified(hashes: hashes) { metadataOnly.append(.illustration(item)) }
                    else { transfers.append(item) }
                }
                try checkCurrent(rev)
                if !metadataOnly.isEmpty { snapshot = try await cache.apply(metadataOnly, keepHashes: protected); try checkCurrent(rev); publish(snapshot) }

                var downloadErr: Error?
                if !transfers.isEmpty {
                    await withTaskGroup(of: Result<(LifeIllustration, [String: URL]), Error>.self) { group in
                        var it = transfers.makeIterator()
                        func enqueueNext() {
                            guard let item = it.next() else { return }
                            group.addTask { do { return .success(try await Self.ensureAssets(for: item, client: client, cache: cache)) } catch { return .failure(error) } }
                        }
                        for _ in 0..<min(2, transfers.count) { enqueueNext() }
                        while let outcome = await group.next() {
                            if Task.isCancelled || self.revision != rev { group.cancelAll(); break }
                            switch outcome {
                            case .success(let (item, urls)):
                                do {
                                    snapshot = try await cache.apply([.illustration(item)], keepHashes: protected)
                                    if self.revision == rev, !Task.isCancelled { assetURLs.merge(urls) { _, n in n }; publish(snapshot) }
                                } catch { if downloadErr == nil { downloadErr = error } }
                            case .failure(let e): if downloadErr == nil { downloadErr = e }
                            }
                            if !Task.isCancelled, self.revision == rev { enqueueNext() }
                        }
                    }
                }
                try checkCurrent(rev); if let downloadErr { throw downloadErr }
                if cursor != snapshot.cursor || !tombstones.isEmpty { snapshot = try await cache.apply([], cursor: cursor) }
                let expected = Set(snapshot.items.values.flatMap { [$0.thumbnailSha256, $0.assetSha256] })
                if changes.isEmpty, cachedItems.count == snapshot.items.count, expected.isSubset(of: assetURLs.keys), await cache.allVerified(hashes: expected) {
                    if error != nil { error = nil }; return
                }
                var urls: [String: URL] = [:]
                for item in snapshot.items.values {
                    for hash in Set([item.thumbnailSha256, item.assetSha256]) where urls[hash] == nil {
                        if let u = try await cache.verifiedURL(sha256: hash) { urls[hash] = u }
                        else {
                            let data = try await client.lifeIllustrationAsset(sha256: hash); try checkCurrent(rev)
                            let saved = try await cache.saveAsset(data, sha256: hash); urls[hash] = saved; assetURLs[hash] = saved
                        }
                    }
                }
                try checkCurrent(rev); if assetURLs != urls { assetURLs = urls }; publish(snapshot); if error != nil { error = nil }
            } catch {
                guard self.revision == rev else { return }
                self.synchronizationFailure = error; guard !AgentTransportFailure.isCancelled(error) else { return }
                self.error = error.localizedDescription
                if case AgentClientError.http(let st, _, _, _) = error, [401, 403, 404].contains(st) {
                    if st == 401 { onAuthenticationRequired?(error) }
                    self.settings = LifeIllustrationSettings(); self.hasLoadedSettings = false; try? await cache.saveSettings(nil)
                } else {
                    onLinkFailure?(error)
                    if !self.hasLoadedSettings, AgentTransportFailure.isTransient(error) { await hydrateCachedIllustrations(cache: cache, revision: rev) }
                }
            }
        }
        refreshTask = task; await task.value
    }

    private nonisolated static func ensureAssets(for item: LifeIllustration, client: AgentClient, cache: LifeIllustrationCache) async throws -> (LifeIllustration, [String: URL]) {
        var resolved: [String: URL] = [:]
        for hash in [item.thumbnailSha256, item.assetSha256] where resolved[hash] == nil {
            if let u = try await cache.verifiedURL(sha256: hash) { resolved[hash] = u }
            else { let data = try await client.lifeIllustrationAsset(sha256: hash); try Task.checkCancellation(); resolved[hash] = try await cache.saveAsset(data, sha256: hash) }
        }
        return (item, resolved)
    }

    private func mutateSettings(_ op: (AgentClient) async throws -> LifeIllustrationSettings) async throws {
        guard !mutating, let client else { throw LifeIllustrationError.unavailable }
        mutating = true; defer { mutating = false }
        await cancelRefresh(); let rev = revision, c = cache
        do {
            let updated = try await op(client); try checkCurrent(rev)
            try? await c?.saveSettings(updated); try checkCurrent(rev)
            settings = updated; hasLoadedSettings = true; error = nil
        } catch { self.error = error.localizedDescription; throw error }
    }

    public func updateSettings(enabled: Bool, intervalHours: Int) async throws { try await mutateSettings { try await $0.updateLifeIllustrationSettings(enabled: enabled, intervalHours: intervalHours) } }
    public func retryIncomplete() async throws { try await mutateSettings { try await $0.retryLifeIllustrations() } }

    public func delete(_ item: LifeIllustration) async throws {
        guard !mutating, let client, let cache else { throw LifeIllustrationError.unavailable }
        mutating = true; defer { mutating = false }
        await cancelRefresh(); let rev = revision
        do {
            let tombstone = try await client.deleteLifeIllustration(id: item.id); try checkCurrent(rev)
            let snapshot = try await cache.apply([.tombstone(tombstone)]); try checkCurrent(rev)
            publish(snapshot); pruneAssetURLs(); error = nil
        } catch { self.error = error.localizedDescription; throw error }
    }

    private func cancelRefresh() async {
        revision += 1
        let h = hydrateTask; hydrateTask?.cancel(); await h?.value; hydrateTask = nil
        let t = refreshTask; refreshTask?.cancel(); await t?.value; refreshTask = nil; isRefreshing = false
    }

    private func checkCurrent(_ rev: Int) throws { try Task.checkCancellation(); guard self.revision == rev else { throw CancellationError() } }

    private func publish(_ snapshot: LifeIllustrationCache.Snapshot) {
        let sorted = snapshot.items.values.sorted { $0.windowStart == $1.windowStart ? $0.id < $1.id : $0.windowStart < $1.windowStart }
        if cachedItems != sorted { cachedItems = sorted; cachedItemIDs = Set(sorted.map(\.id)) }
        rebuildReadyProjection()
    }

    private func pruneAssetURLs() {
        let referenced = Set(cachedItems.flatMap { [$0.assetSha256, $0.thumbnailSha256] })
        let filtered = assetURLs.filter { referenced.contains($0.key) }
        if assetURLs != filtered { assetURLs = filtered; rebuildReadyProjection() }
    }

    private func rebuildReadyProjection() {
        let nextReady = cachedItems.filter { assetURLs[$0.thumbnailSha256] != nil }
        guard readyItems != nextReady else { return }
        readyItems = nextReady
        var byDay: [String: [LifeIllustration]] = [:]
        for item in nextReady { for day in item.naturalDays { byDay[day, default: []].append(item) } }
        readyItemsByDay = byDay
    }
}

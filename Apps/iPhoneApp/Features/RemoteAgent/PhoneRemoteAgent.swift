import AVFoundation
import Foundation
import Network
import Observation
import Security
import UIKit
import MoMoAgentClient
import MoMoAgentRTC
import MoMoArchive

@MainActor @Observable
final class PhoneRemoteAgent {
    private(set) var context: PhoneContextSync?
    let lifeIllustrations: LifeIllustrationStore
    var transcriptionFingerprint: String? {
        didSet { context?.configurationFingerprint = transcriptionFingerprint }
    }
    @ObservationIgnored var onSummariesChanged: (() -> Void)?

    func cachedRecordingSummaries(_ revisions: [String]) -> [String: String] {
        context?.recordingSummaries?.cachedSummaries(for: revisions) ?? [:]
    }

    func summarizeRecordings(_ windows: [TimelineWindow]) async throws -> [String: String] {
        guard let summaries = context?.recordingSummaries else { return [:] }
        return try await summaries.summaries(for: windows)
    }
    private(set) var deviceTelemetry: PhoneDeviceTelemetrySync?
    private(set) var health: PhoneHealthSync?
    private(set) var sources: PhoneSourcesSync?
    private(set) var sourcesFailure: String?
    private(set) var network: AgentRTCTransport?
    @ObservationIgnored private var latestWatchStatus: WatchStatusObservation?

    func updateWatchStatus(_ observation: WatchStatusObservation?) {
        latestWatchStatus = observation
        deviceTelemetry?.updateWatchStatus(observation, expectedLibraryID: archive.libraryInstanceID)
    }
    @ObservationIgnored private let archive: ArchiveStore
    @ObservationIgnored private let deviceID: UUID
    private(set) var store: RemoteTaskStore?
    private(set) var desktopClient: AgentClient?
    private(set) var speechDataClient: AgentClient?
    private(set) var desktopClientID = UUID()
    private(set) var cachedVoiceprintProfiles: [VoiceprintProfile] = []
    private(set) var hasLoadedVoiceprintProfiles = false
    @ObservationIgnored private var voiceprintRefreshTask: Task<[VoiceprintProfile], Error>?
    @ObservationIgnored private var voiceprintCacheFile: URL { directory.appendingPathComponent("voiceprint-profiles.json") }
    @ObservationIgnored var hasPendingAudioUpload: (@MainActor () -> Bool)?
    @ObservationIgnored var onAudioRelayCycle: (@MainActor () async throws -> Void)?
    @ObservationIgnored var onAudioRelayCancel: (@MainActor () -> Void)?
    @ObservationIgnored var onNetworkPathRecovered: (@MainActor () -> Void)?
    @ObservationIgnored var onConnectionConfirmed: (@MainActor () -> Void)?
    private(set) var connection: AgentConnection?
    var failure: String?
    @ObservationIgnored private(set) var readingPosition: ChatReadingPosition?
    var connecting: Bool { pairingInProgress || recovering }
    private(set) var pairingInProgress = false
    private var recovering = false
    let notifications = PhoneNotifications()
    let pairing: PhonePairing
    let tailnet: EmbeddedTailnet
    enum SetupStep: String, Codable { case welcome, connect, completed, deferred }
    private(set) var setupStep = SetupStep.welcome
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private var active = false
    @ObservationIgnored private var backgroundInboxReads = 0
    @ObservationIgnored private var recoveryTask: Task<Void, Never>?
    @ObservationIgnored private var autoReconnectTask: Task<Void, Never>?
    @ObservationIgnored private var autoReconnectAttempt = 0
    @ObservationIgnored private var sceneGeneration = UUID()
    @ObservationIgnored private var recoveryID = UUID()
    @ObservationIgnored private var ancillaryStarted = false
    @ObservationIgnored private var queuedRecovery: Bool?
    @ObservationIgnored private var connectionConfirmation: UInt64 = 0
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var lastPathSignature: String?
    @ObservationIgnored lazy var contextDelivery = PhoneContextDelivery(
        needsDelivery: { [weak self] in
            guard let self, self.store?.canContactServer != false else { return false }
            return self.hasPendingAudioUpload?() == true
                || self.context?.needsDelivery == true
                || self.context?.needsIllustrationRefresh == true
        }, deliver: { [weak self] in
            guard let self, let context = self.context else { throw CancellationError() }
            do {
                try await self.onAudioRelayCycle?()
            } catch {
                if case AgentClientError.http(401, _, _, _) = error { self.store?.recordConnectionFailure(error) }
                throw error
            }
            if self.hasBackgroundBudget(minimumSeconds: 5) {
                await context.recordingSummaries?.resolveReadySummaries(timeout: 8)
            }
            if context.needsDelivery { try await context.synchronize(includeMemories: false) }
            let sourceRevision = context.sourceChangeRevision
            do {
                try context.requestIllustrationRefresh()
                try await self.lifeIllustrations.synchronize()
                try context.didRefreshIllustrations(enabled: self.lifeIllustrations.settings.enabled, sourceRevision: sourceRevision)
            } catch {
                if case AgentClientError.http(401, _, _, _) = error { self.store?.recordConnectionFailure(error) }
                throw error
            }
            await self.piggybackSituationalContextAfterDelivery()
        }, prepare: { [weak self] in
            guard let self else { return }
            if self.connection?.network == "tailscale" {
                self.tailnet.prepareForForeground(peer: self.connection?.baseURL.host)
            } else { self.network?.resume() }
        }, suspend: { [weak self] in self?.suspendTransportIfIdle() },
        cancel: { [weak self] in
            guard let self else { return }
            self.onAudioRelayCancel?()
            self.context?.cancelSynchronization()
            self.lifeIllustrations.cancelSynchronization()
        },
        schedule: { [weak self] pending in
            guard let self else { return }
            let urgent = self.hasPendingAudioUpload?() == true
                || self.context?.needsDelivery == true
                || self.lifeIllustrations.error != nil
                || self.context?.hasUnfinishedIllustrationDownload == true
                || self.lifeIllustrations.settings.pendingCount > 0
            PhoneContextDeliveryScheduler.schedule(pending: pending, minimumDelay: urgent ? 5 * 60 : 15 * 60)
        })
    @ObservationIgnored private lazy var replyContinuation = PhoneReplyContinuation(
        pending: { [weak self] in
            self?.store.map { $0.hasActiveTask || $0.waitingForReply } ?? false
        },
        suspend: { [weak self] in
            self?.suspendTransportIfIdle()
        })

    init(directory: URL, archive: ArchiveStore, deviceID: UUID) throws {
        self.archive = archive; self.deviceID = deviceID
        self.directory = directory
        lifeIllustrations = LifeIllustrationStore(directory: directory.appendingPathComponent("life-illustrations"))
        tailnet = EmbeddedTailnet(directory: directory.appendingPathComponent("tailscale"), device: "phone")
        let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: protection)
        try? FileManager.default.setAttributes(protection, ofItemAtPath: directory.path)
        if let rawProfiles = try? Data(contentsOf: directory.appendingPathComponent("voiceprint-profiles.json")),
           let decoded = try? JSONDecoder().decode([VoiceprintProfile].self, from: rawProfiles) {
            cachedVoiceprintProfiles = decoded
            hasLoadedVoiceprintProfiles = true
        }
        pairing = try PhonePairing(directory: directory)
        notifications.agent = self
        let setupFile = directory.appendingPathComponent("onboarding.json")
        if FileManager.default.fileExists(atPath: setupFile.path) {
            setupStep = try JSONDecoder().decode(SetupStep.self, from: Data(contentsOf: setupFile))
            try? FileManager.default.setAttributes(protection, ofItemAtPath: setupFile.path)
        } else if FileManager.default.fileExists(atPath: directory.appendingPathComponent("connection.json").path) {
            setupStep = .completed
        }
        let file = directory.appendingPathComponent("connection.json")
        if FileManager.default.fileExists(atPath: file.path) {
            // Invalid configuration is not permission to forget the journal or use a local Agent.
            connection = try JSONDecoder().decode(AgentConnection.self, from: Data(contentsOf: file))
            try? FileManager.default.setAttributes(protection, ofItemAtPath: file.path)
            do {
                if let connection {
                    let key = try Self.readKey(connection.instanceID)
                    let restored = try makeStore(connection, key: key)
                    store = restored.tasks; context = restored.sync; deviceTelemetry = restored.telemetry; health = restored.health; sources = restored.sources; network = restored.network; desktopClient = restored.desktop; speechDataClient = restored.dataClient
                    if let pending = pairing.pending, pending.invitation.canReuseCredential(from: connection), pending.credential == key {
                        try? pairing.clear()
                        if setupStep == .connect { advanceSetup(.completed) }
                    }
                }
            } catch { failure = error.localizedDescription }
        }
    }

    @discardableResult
    func connect(configuration: String, credential: String, requestConfiguration: URLSessionConfiguration = .ephemeral) async -> Bool {
        guard !pairingInProgress else { return false }
        cancelRecovery()
        pairingInProgress = true
        defer { pairingInProgress = false }
        do {
            let proposed = try JSONDecoder().decode(AgentConnection.self, from: Data(configuration.utf8))
            guard connection == nil || connection?.hasSameIdentity(as: proposed) == true else { throw ConnectionError.identityChanged }
            let key = credential.trimmingCharacters(in: .whitespacesAndNewlines)
            let route = try transport(for: proposed)
            let client = try AgentClient(baseURL: proposed.baseURL, credential: key, assistantID: proposed.assistantID, configuration: requestConfiguration, transport: route)
            let capabilities = try await client.capabilities()
            guard capabilities.features.runSubmission == true,
                  capabilities.features.runsIdempotency?.durable == true else { throw ConnectionError.unsupported }
            guard let dataURL = proposed.dataURL else { throw ConnectionError.unsupported }
            let contextClient = try AgentClient(baseURL: dataURL, credential: key, assistantID: proposed.assistantID, configuration: requestConfiguration, transport: route)
            let status = try await contextClient.contextStatus()
            guard status.workspaceId == proposed.workspaceID, status.sourceSync,
                  status.memoryWriter == "SuperAgent" else { throw ConnectionError.identityChanged }
            let restored = try makeStore(proposed, key: key, configuration: requestConfiguration)
            if connection?.network != proposed.network || connection?.baseURL != proposed.baseURL {
                try restored.sync.allowSourceDeliveryRetry()
            }
            let previousKey = try? Self.readKey(proposed.instanceID)
            try Self.writeKey(key, id: proposed.instanceID)
            do {
                try JSONEncoder().encode(proposed).write(
                    to: directory.appendingPathComponent("connection.json"),
                    options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
                )
            }
            catch {
                if let previousKey { try Self.writeKey(previousKey, id: proposed.instanceID) }
                throw error
            }
            cancelRecovery()
            contextDelivery.expire()
            store?.background(); context?.background(); deviceTelemetry?.background(); health?.background(); sources?.background(); network?.suspend()
            connection = proposed; store = restored.tasks; context = restored.sync; deviceTelemetry = restored.telemetry; health = restored.health; sources = restored.sources; network = restored.network; desktopClient = restored.desktop; speechDataClient = restored.dataClient; failure = nil
            desktopClientID = UUID()
            notifications.start()
            pairingInProgress = false
            if active { beginRecovery() }
            onSummariesChanged?()
            sourcesChanged()
            return true
        } catch {
            failure = AgentTransportFailure.isTransient(error) ? String(localized: "暂时无法连接 Mac，请重试，无需重新扫码。") : error.localizedDescription
            return false
        }
    }

    func advanceSetup(_ step: SetupStep) {
        do {
            try JSONEncoder().encode(step).write(
                to: directory.appendingPathComponent("onboarding.json"),
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            setupStep = step
        } catch { failure = error.localizedDescription }
    }

    func pairingCredential(for invitation: PairingInvitation) throws -> String? {
        // A QR is untrusted: never send a saved secret to a different origin.
        guard let connection, invitation.canReuseCredential(from: connection) else { return nil }
        return try Self.readKey(connection.instanceID)
    }

    func reconnect() async {
        let scene = sceneGeneration
        beginRecovery(userInitiated: true)
        while !Task.isCancelled, sceneGeneration == scene, let current = recoveryTask {
            await current.value
        }
    }

    private func cancelRecovery() {
        if recoveryTask != nil {
            tailnet.diagnostics.recordLink("recovery", "cancelled", details: ["attempt": recoveryID.uuidString])
        }
        sceneGeneration = UUID(); recoveryID = UUID()
        recoveryTask?.cancel(); recoveryTask = nil
        autoReconnectTask?.cancel(); autoReconnectTask = nil
        autoReconnectAttempt = 0
        queuedRecovery = nil
        ancillaryStarted = false
        recovering = false
    }

    private func scheduleAutoReconnect() {
        guard active, autoReconnectTask == nil, let store, store.canContactServer else { return }
        let scene = sceneGeneration
        let step = min(autoReconnectAttempt, 4)
        autoReconnectAttempt += 1
        let delaySeconds = min(15.0, 1.5 * pow(2.0, Double(step)))
        autoReconnectTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delaySeconds)) } catch { return }
            guard let self, !Task.isCancelled, self.active, self.sceneGeneration == scene else { return }
            self.autoReconnectTask = nil
            guard self.store?.canContactServer == true,
                  (self.failure != nil || !self.ancillaryStarted || self.store?.connectionState != .ready) else { return }
            self.beginRecovery(trigger: "auto-retry")
        }
    }

    private func beginRecovery(userInitiated: Bool = false, trigger: String = "foreground") {
        guard let connection, let store, let client = desktopClient else { return }
        if recoveryTask != nil {
            queuedRecovery = (queuedRecovery ?? false) || userInitiated
            return
        }
        guard !connecting else { return }
        guard store.canContactServer || userInitiated else { return }
        autoReconnectTask?.cancel(); autoReconnectTask = nil
        if userInitiated { autoReconnectAttempt = 0 }
        ancillaryStarted = false
        if connection.network != "tailscale" {
            network?.resume()
            if active, store.canContactServer {
                store.foreground(); context?.foreground()
            }
        }
        let scene = sceneGeneration, owner = UUID(), confirmation = connectionConfirmation
        let shouldShowConnecting = userInitiated
            || store.connectionState != .ready
            || failure != nil
            || (connection.network == "tailscale" && tailnet.state != "Running")
        recoveryID = owner; recovering = shouldShowConnecting; failure = nil
        tailnet.diagnostics.recordLink("recovery", "started", details: ["attempt": owner.uuidString,
            "generation": scene.uuidString, "trigger": userInitiated ? "manual" : trigger])
        let sync = context
        recoveryTask = Task { [weak self, weak store, weak sync] in
            guard let self, let store else { return }
            defer {
                if self.recoveryID == owner {
                    self.recoveryTask = nil; self.recovering = false
                    if let manual = self.queuedRecovery {
                        self.queuedRecovery = nil
                        if self.active || manual { self.beginRecovery(userInitiated: manual, trigger: "coalesced") }
                    }
                }
            }
            do {
                if connection.network == "tailscale" {
                    await self.tailnet.ensureForegroundReady(peer: connection.baseURL.host)
                    try Task.checkCancellation()
                    guard self.sceneGeneration == scene, self.recoveryID == owner, self.store === store else { return }
                    if self.active, store.canContactServer {
                        store.foreground(); sync?.foreground()
                    }
                }
                let probeTimeout: Duration = (connection.network == "tailscale" && self.tailnet.state != "Running")
                    ? .seconds(25) : .seconds(12)
                try await Self.probeCapabilities(client, timeout: probeTimeout)
                try Task.checkCancellation()
                guard self.sceneGeneration == scene, self.recoveryID == owner, self.store === store else { return }
                if !store.canContactServer {
                    store.resumeAfterCredentialVerification()
                    sync?.resumeAfterCredentialVerification()
                    if self.active { store.foreground(); sync?.foreground() }
                }
                // Capabilities succeeded: Mac is reachable and authenticated right now.
                // Clear `recovering` immediately so the UI shows "已连接" instead of staying stuck
                // on "正在连接" while multi-page memories & chat history refresh in the background.
                self.connectionConfirmed(store)
                if userInitiated { try sync?.allowSourceDeliveryRetry(); self.contextDelivery.request() }
                Task { [weak self, weak store, weak sync] in
                    guard let self, self.sceneGeneration == scene, !Task.isCancelled else { return }
                    async let chat: Void = store?.retryConnection(ifNeeded: true) ?? ()
                    async let memories: Void = sync?.refreshMemories() ?? ()
                    _ = await (chat, memories)
                }
                guard self.sceneGeneration == scene, self.recoveryID == owner, !Task.isCancelled else { return }
            } catch {
                guard self.sceneGeneration == scene, self.recoveryID == owner, self.store === store,
                      !Task.isCancelled, !AgentTransportFailure.isCancelled(error) else { return }
                // A late failed probe cannot undo newer authenticated traffic on the same scene.
                if AgentTransportFailure.isTransient(error), self.connectionConfirmation != confirmation { return }
                self.tailnet.diagnostics.recordLink("recovery", "failed", details: ["attempt": owner.uuidString], error: error)
                store.recordConnectionFailure(error)
                self.failure = AgentTransportFailure.isTransient(error)
                    ? String(localized: "暂时无法连接 Mac，正在自动重连…") : error.localizedDescription
                if AgentTransportFailure.isTransient(error) {
                    self.scheduleAutoReconnect()
                }
            }
        }
    }

    private func connectionConfirmed(_ confirmedStore: RemoteTaskStore) {
        guard store === confirmedStore, active, confirmedStore.canContactServer else { return }
        connectionConfirmation &+= 1
        autoReconnectTask?.cancel(); autoReconnectTask = nil
        autoReconnectAttempt = 0
        recovering = false
        failure = nil
        guard !ancillaryStarted else { return }
        ancillaryStarted = true
        tailnet.diagnostics.recordLink("recovery", "authenticated", details: ["attempt": recoveryID.uuidString,
            "generation": sceneGeneration.uuidString])
        deviceTelemetry?.foreground(); health?.foreground(); sources?.foreground(); notifications.foreground()
        lifeIllustrations.startPolling()
        contextDelivery.request()
        onConnectionConfirmed?()
        // Silently pre-warm the compact voiceprint roster and pull any Mac-ready summaries in the background
        // so opening "人物与声纹" or speaker labeling renders instantly with zero blank spinner.
        Task { [weak self] in
            guard let self else { return }
            _ = try? await self.refreshVoiceprintProfiles(compact: true, timeout: 15)
            await self.context?.recordingSummaries?.resolveReadySummaries(timeout: 12)
        }
    }

    func resolveReadySummariesSoon() {
        Task { [weak self] in
            await self?.context?.recordingSummaries?.resolveReadySummaries(timeout: 12)
        }
    }

    @discardableResult
    func refreshVoiceprintProfiles(compact: Bool = true, timeout: TimeInterval = 15) async throws -> [VoiceprintProfile] {
        guard let client = speechDataClient else { return cachedVoiceprintProfiles }
        if let existing = voiceprintRefreshTask {
            return try await existing.value
        }
        let task = Task<[VoiceprintProfile], Error> {
            try await client.voiceprintProfiles(compact: compact, timeout: timeout)
        }
        voiceprintRefreshTask = task
        defer { voiceprintRefreshTask = nil }
        let fresh = try await task.value
        storeVoiceprintProfilesCache(fresh)
        return fresh
    }

    func upsertCachedVoiceprintProfile(_ profile: VoiceprintProfile) {
        var updated = cachedVoiceprintProfiles
        if let idx = updated.firstIndex(where: { $0.id == profile.id }) {
            updated[idx] = profile
        } else {
            updated.append(profile)
        }
        storeVoiceprintProfilesCache(updated)
    }

    func applyOptimisticVoiceprintProfile(name: String, isOwner: Bool) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if isOwner {
            guard !cachedVoiceprintProfiles.contains(where: \.isOwner) else { return }
        } else if cachedVoiceprintProfiles.contains(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return
        }
        let placeholder = VoiceprintProfile(
            id: "optimistic-\(UUID().uuidString.lowercased())",
            name: trimmed,
            isOwner: isOwner
        )
        var updated = cachedVoiceprintProfiles
        if isOwner { updated.insert(placeholder, at: 0) } else { updated.append(placeholder) }
        storeVoiceprintProfilesCache(updated)
    }

    func removeCachedVoiceprintProfile(id: String) {
        var updated = cachedVoiceprintProfiles
        updated.removeAll { $0.id == id }
        storeVoiceprintProfilesCache(updated)
    }

    private func storeVoiceprintProfilesCache(_ profiles: [VoiceprintProfile]) {
        cachedVoiceprintProfiles = profiles
        hasLoadedVoiceprintProfiles = true
        if let encoded = try? JSONEncoder().encode(profiles) {
            try? encoded.write(to: voiceprintCacheFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    private func hasBackgroundBudget(minimumSeconds: TimeInterval) -> Bool {
        guard UIApplication.shared.applicationState == .background else { return true }
        return UIApplication.shared.backgroundTimeRemaining >= minimumSeconds
    }

    private func piggybackSituationalContextAfterDelivery() async {
        guard !Task.isCancelled, store?.canContactServer != false else { return }
        if hasBackgroundBudget(minimumSeconds: 4),
           let telemetry = deviceTelemetry,
           telemetry.shouldRefreshOpportunistically(minimumInterval: 5 * 60) {
            await telemetry.refresh()
        }
        guard !Task.isCancelled, store?.canContactServer != false else { return }
        if hasBackgroundBudget(minimumSeconds: 8),
           let health,
           health.shouldRefreshOpportunistically(minimumInterval: 15 * 60) {
            await health.refresh()
        }
        guard !Task.isCancelled, store?.canContactServer != false else { return }
        if hasBackgroundBudget(minimumSeconds: 8), let sources {
            await sources.refreshOpportunistically(minimumInterval: 15 * 60)
        }
    }

    private nonisolated static func probeCapabilities(_ client: AgentClient, timeout: Duration) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { _ = try await client.capabilities() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw URLError(.timedOut)
            }
            try await group.next()
            group.cancelAll()
        }
    }

    func prewarmForLaunch() {
        guard connection?.network == "tailscale", store?.canContactServer != false else { return }
        tailnet.prewarm(peer: connection?.baseURL.host)
    }

    func foreground() {
        guard !active else { return }
        active = true
        sceneGeneration = UUID(); ancillaryStarted = false
        replyContinuation.foreground()
        startPathMonitor()
        beginRecovery()
        onSummariesChanged?()
    }
    func leavingForeground() {
        active = false
        cancelRecovery()
        stopPathMonitor()
        context?.stopPolling(); deviceTelemetry?.background(); health?.background(); sources?.background(); notifications.background()
        lifeIllustrations.stopPolling()
        replyContinuation.leavingForeground()
        if lifeIllustrations.settings.enabled || lifeIllustrations.isRefreshing {
            do { try context?.requestIllustrationRefresh() }
            catch { failure = String(localized: "同步进度暂时无法保存，已有图片仍保留在手机。") }
        }
        contextDelivery.request()
    }
    func background() {
        if connection != nil { PhoneInboxRefresh.schedule() }
        replyContinuation.background()
    }

    func refreshInboxInBackground() async throws -> Bool {
        guard !active else { return false }
        guard let store, store.canContactServer else { throw URLError(.resourceUnavailable) }
        backgroundInboxReads += 1
        defer {
            backgroundInboxReads -= 1
            suspendTransportIfIdle()
        }
        if connection?.network == "tailscale" { await tailnet.ensureForegroundReady(peer: connection?.baseURL.host) }
        else { network?.resume() }
        return try await store.refreshInboxInBackground()
    }

    private func suspendTransportIfIdle() {
        guard !active, backgroundInboxReads == 0, !replyContinuation.isActive, !contextDelivery.isActive else { return }
        context?.background(); store?.background(); network?.suspend()
        lifeIllustrations.cancelSynchronization()
        tailnet.suspendSessions()
    }

    func sourcesChanged() {
        guard store?.canContactServer != false, let context else { return }
        do { try context.markSourcesChanged() }
        catch {
            failure = String(localized: "同步进度暂时无法保存，录音原文仍保留在手机。")
            return
        }
        if !active || ancillaryStarted { contextDelivery.request() }
    }

    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            let interfaces = path.availableInterfaces.filter { path.usesInterfaceType($0.type) }
                .map { "\($0.type):\($0.name)" }.sorted().joined(separator: ",")
            let signature = "\(path.status):\(interfaces)"
            Task { @MainActor [weak self, weak monitor] in
                guard let self, let monitor, self.pathMonitor === monitor, self.active else { return }
                let previous = self.lastPathSignature
                self.lastPathSignature = signature
                guard path.status == .satisfied, previous != nil, previous != signature,
                      self.store?.canContactServer != false else { return }
                self.beginRecovery(trigger: "network-path")
                self.onNetworkPathRecovered?()
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.momoagent.remote.path"))
    }

    private func stopPathMonitor() {
        pathMonitor?.cancel(); pathMonitor = nil; lastPathSignature = nil
    }

    func rememberReadingPosition(_ position: ChatReadingPosition) {
        guard position.isValid, position.sessionID == connection?.assistantID else { return }
        readingPosition = position
        let visible = Set(position.visibleMessageIDs ?? [])
        notifications.rendered(messageIDs: visible, failedRunIDs: Set(visible.filter { $0.hasPrefix("run-status-") }.map { String($0.dropFirst(11)) }))
    }

    private(set) var recordingReferenceFailure: String?

    func selectSources(_ sources: [SourceReference], title: String) {
        guard let store, !sources.isEmpty else { return }
        let grouped = Dictionary(grouping: sources, by: \.sessionID)
        var sessions: [AgentAttachment.RecordingReference.Session] = []
        for (id, references) in grouped.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            guard let first = references.first,
                  references.allSatisfy({ $0.transcriptVersion == first.transcriptVersion && $0.generation == first.generation }) else {
                recordingReferenceFailure = PhoneContextSync.SyncError.sourceChanged.localizedDescription
                return
            }
            sessions.append(.init(sessionID: id, version: first.transcriptVersion, generation: first.generation,
                                  spanIDs: Set(references.map(\.spanID)).sorted { $0.uuidString < $1.uuidString }))
        }
        let reference = AgentAttachment.RecordingReference(libraryID: archive.libraryInstanceID, sessions: sessions)
        let attachment = AgentAttachment(name: title, kind: .document, mediaType: "application/vnd.momo.recording-reference",
                                         byteCount: 0, recording: reference)
        let oldHeader = String(localized: "请根据这些录音稿帮我梳理要做的事：\n")
        let oldDraft = store.draft
        let generated = oldDraft.hasPrefix(oldHeader) && oldDraft.dropFirst(oldHeader.count)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .allSatisfy { line in
                guard let url = URL(string: String(line)) else { return false }
                return RecordingSourceURL.source(for: url) != nil
            }
        do {
            try store.setRecordingAttachment(attachment, replacingDraft: generated ? "" : nil)
            recordingReferenceFailure = nil
        } catch is AttachmentError {
            recordingReferenceFailure = String(localized: "无法添加录音引用，请检查附件数量或重新选择较短的录音。")
        } catch {
            recordingReferenceFailure = error.localizedDescription
        }
    }

    private func transport(for connection: AgentConnection) throws -> (any AgentTransport)? {
        if connection.network == "relay" {
            guard let code = connection.relayCode else { throw ConnectionError.unsupported }
            return try RelayTransport(endpoint: connection.baseURL, code: code)
        }
        guard connection.network == nil || connection.network == "tailscale" else { throw ConnectionError.unsupported }
        return connection.network == "tailscale" ? EmbeddedTailnetTransport(network: tailnet, endpoint: connection.baseURL) : nil
    }

    /// Routes iPhone short dictation to Mac's CoreML MOSS engine (`POST /context/v1/speech/dictate`).
    /// Encodes to compact 16 kHz AAC (.m4a, ~4 KB/s) so clips up to 120s stay well below Relay's 512 KB cap.
    func dictateAudio(samples: [Float]) async throws -> String {
        guard let client = speechDataClient else {
            throw ChatVoiceFailure.unavailable
        }
        guard !samples.isEmpty else {
            throw ChatVoiceFailure.empty
        }
        let (audioBytes, filename): (Data, String)
        if let aac = Self.encodeAAC(samples: samples, sampleRate: 16_000) {
            audioBytes = aac
            filename = "dictate.m4a"
        } else {
            audioBytes = Self.encodePCM16WAV(samples: samples, sampleRate: 16_000)
            filename = "dictate.wav"
        }
        let response = try await client.dictateAudio(audioBytes, filename: filename)
        return response.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func encodeAAC(samples: [Float], sampleRate: Double) -> Data? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dictate-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        guard let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let ch = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            if let base = src.baseAddress {
                ch.update(from: base, count: samples.count)
            }
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
        ]
        do {
            do {
                let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
                try file.write(from: buffer)
            }
            let data = try Data(contentsOf: url)
            return data.isEmpty ? nil : data
        } catch {
            return nil
        }
    }

    private nonisolated static func encodePCM16WAV(samples: [Float], sampleRate: UInt32) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = numChannels * (bitsPerSample / 8)
        let dataSize: UInt32 = UInt32(samples.count * 2)
        let chunkSize: UInt32 = 36 + dataSize

        var data = Data(capacity: Int(44 + dataSize))
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        appendLE(chunkSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(numChannels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        for s in samples {
            let clamped = max(-1.0, min(1.0, s))
            let sample16 = Int16((clamped * 32767.0).rounded())
            appendLE(sample16)
        }
        return data
    }

    private func makeStore(_ connection: AgentConnection, key: String, configuration: URLSessionConfiguration = .ephemeral) throws -> (tasks: RemoteTaskStore, sync: PhoneContextSync, telemetry: PhoneDeviceTelemetrySync?, health: PhoneHealthSync?, sources: PhoneSourcesSync?, network: AgentRTCTransport?, desktop: AgentClient, dataClient: AgentClient?) {
        let network = connection.network == nil ? try AgentRTCTransport(connection: connection, credential: key) : nil
        let route = try transport(for: connection) ?? network
        let client = try AgentClient(baseURL: connection.baseURL, credential: key, assistantID: connection.assistantID, configuration: configuration, transport: route)
        let sync = try PhoneContextSync(directory: directory, archive: archive, deviceID: deviceID, connection: connection, key: key, transport: route)
        sync.configurationFingerprint = transcriptionFingerprint
        let telemetry = try? PhoneDeviceTelemetrySync(
            directory: directory,
            deviceID: deviceID,
            connection: connection,
            key: key,
            transport: route,
            expectedLibraryID: archive.libraryInstanceID,
            initialWatchStatus: latestWatchStatus
        )
        let health = try? PhoneHealthSync(directory: directory, deviceID: deviceID, connection: connection, key: key, transport: route)
        let sources: PhoneSourcesSync?
        do {
            sources = try PhoneSourcesSync(directory: directory, deviceID: deviceID, connection: connection, key: key,
                                          transport: route, reader: PhoneSourcesReader(directory: directory))
            sourcesFailure = nil
        } catch {
            // A protected/unreadable source file must not disable chat or discard source consent/data.
            sources = nil; sourcesFailure = String(localized: "资料来源暂时无法读取，请解锁后重新打开 App。")
        }
        let tasks = try Self.openTaskStore(file: directory.appendingPathComponent("tasks.json"), connection: connection, client: client)
        tasks.onConnectionDiagnostic = tailnet.diagnostics.recordChat
        tasks.onAuthenticationRequired = { [weak self, weak tasks, weak sync] in
            guard let self, let tasks, self.store === tasks else { return }
            self.cancelRecovery()
            sync?.background(); self.deviceTelemetry?.background(); self.health?.background(); self.sources?.background(); self.network?.suspend(); self.notifications.background()
            self.lifeIllustrations.stopPolling()
            self.lifeIllustrations.invalidateSupport()
        }
        tasks.onConnectionRestored = { [weak self, weak tasks] in
            guard let tasks else { return }
            self?.connectionConfirmed(tasks)
        }
        sync.onConnectionConfirmed = { [weak self, weak tasks] in
            guard let tasks else { return }
            self?.connectionConfirmed(tasks)
        }
        sync.onAuthenticationRequired = { [weak tasks] error in tasks?.recordConnectionFailure(error) }
        sync.recordingSummaries?.onAuthenticationRequired = { [weak tasks] error in tasks?.recordConnectionFailure(error) }
        sync.recordingSummaries?.onChanged = { [weak self] in self?.onSummariesChanged?() }
        telemetry?.onAuthenticationRequired = { [weak tasks] error in tasks?.recordConnectionFailure(error) }
        health?.onAuthenticationRequired = { [weak tasks] error in tasks?.recordConnectionFailure(error) }
        sources?.onAuthenticationRequired = { [weak tasks] error in tasks?.recordConnectionFailure(error) }
        tasks.prepareSubmission = { task in
            try await sync.prepareSubmission(input: task.input, attachments: task.attachments ?? [])
        }
        let dataClient: AgentClient?
        if let endpoint = connection.dataURL {
            let dc = try AgentClient(baseURL: endpoint, credential: key, assistantID: connection.assistantID, configuration: configuration, transport: route)
            lifeIllustrations.configure(client: dc, scope: connection.workspaceID.uuidString)
            dataClient = dc
        } else {
            dataClient = nil
        }
        return (tasks, sync, telemetry, health, sources, network, client, dataClient)
    }

    private static func openTaskStore(file: URL, connection: AgentConnection, client: AgentClient) throws -> RemoteTaskStore {
        do {
            return try RemoteTaskStore(file: file, connection: connection, client: client)
        } catch {
            struct Header: Decodable { let connection: AgentConnection }
            if let raw = try? Data(contentsOf: file),
               let header = try? JSONDecoder().decode(Header.self, from: raw),
               !header.connection.hasSameIdentity(as: connection) {
                throw error
            }
            let backup = file.deletingLastPathComponent().appendingPathComponent(file.deletingPathExtension().lastPathComponent + ".corrupted.json")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.moveItem(at: file, to: backup)
            return try RemoteTaskStore(file: file, connection: connection, client: client)
        }
    }

    private static func query(_ id: UUID, service: String = "MoMoAgent.MacConnection") -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: id.uuidString]
    }

    private static func readKey(_ id: UUID) throws -> String {
        for service in ["MoMoAgent.MacConnection", "WatchMyLife.MacConnection"] {
            var request = query(id, service: service); request[kSecReturnData as String] = true
            var result: CFTypeRef?
            if SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
               let data = result as? Data, let key = String(data: data, encoding: .utf8) {
                if service != "MoMoAgent.MacConnection" { try? writeKey(key, id: id) }
                return key
            }
        }
        throw ConnectionError.credentialUnavailable
    }

    private static func writeKey(_ key: String, id: UUID) throws {
        let request = query(id), value = Data(key.utf8)
        let status = SecItemUpdate(request as CFDictionary, [kSecValueData as String: value] as CFDictionary)
        if status == errSecItemNotFound {
            var item = request; item[kSecValueData as String] = value
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw ConnectionError.credentialUnavailable }
        } else if status != errSecSuccess { throw ConnectionError.credentialUnavailable }
    }

    enum ConnectionError: Error, LocalizedError {
        case identityChanged, credentialUnavailable, unsupported
        var errorDescription: String? {
            switch self {
            case .identityChanged: String(localized: "这份任务记录属于原来的 Mac。当前版本不支持直接更换执行身份，请保留原连接核对任务。")
            case .credentialUnavailable: String(localized: "无法读取或保存 Mac 连接密钥，请重新连接。")
            case .unsupported: String(localized: "这台 Mac 尚未提供持久任务能力，请更新 Mac 运行程序。")
            }
        }
    }
}

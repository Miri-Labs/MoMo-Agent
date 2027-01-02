import AVFoundation
import Foundation
import Network
import Observation
import Security
import UIKit
import MoMoAgentClient
import MoMoArchive

@MainActor @Observable
final class PhoneRemoteAgent {
    private(set) var context: PhoneContextSync?
    let lifeIllustrations: LifeIllustrationStore
    let interestReading: InterestReadingStore
    let space: SpaceStore
    let memoryProjection = RemoteMemoryProjection()
    var transcriptionFingerprint: String? { didSet { context?.configurationFingerprint = transcriptionFingerprint } }
    @ObservationIgnored var onSummariesChanged: (() -> Void)?
    @ObservationIgnored var onHealthDisabled: (@MainActor () -> Void)?
    @ObservationIgnored var watchPeerStateLabel: (@MainActor () -> String)?
    @ObservationIgnored var hasPendingAudioUpload: (@MainActor () -> Bool)?
    @ObservationIgnored var shouldDeferBulkBackgroundSync: (@MainActor () -> Bool)?
    @ObservationIgnored var onAudioRelayCycle: (@MainActor (ContinuousClock.Instant?) async throws -> Void)?
    @ObservationIgnored var onAudioRelayCancel: (@MainActor () -> Void)?
    @ObservationIgnored var onConnectionConfirmed: (@MainActor () -> Void)?
    @ObservationIgnored var onOutboxUploadActivityChanged: (@MainActor (Bool) -> Void)?
    @ObservationIgnored var onRemoteTranscriptsInvalidated: (@MainActor () -> Void)?
    @ObservationIgnored var onRemoteSummariesInvalidated: (@MainActor () -> Void)?

    private(set) var deviceTelemetry: PhoneDeviceTelemetrySync?
    private(set) var health: PhoneHealthSync?
    private(set) var sources: PhoneSourcesSync?
    private(set) var sourcesFailure: String?
    private(set) var connectorsSnapshot: ConnectorsStatusSnapshot?
    private(set) var store: RemoteTaskStore?
    private(set) var desktopClient: AgentClient?
    private(set) var backendDataClient: AgentClient?
    private(set) var speechStatus: MacSpeechStatusProbe?
    private(set) var cachedVoiceprintProfiles: [VoiceprintProfile] = []
    private(set) var hasLoadedVoiceprintProfiles = false
    private(set) var desktopClientID = UUID()
    private(set) var connection: AgentConnection?
    private(set) var learnedPreferencesRefreshToken = 0
    private(set) var pairingInProgress = false
    private(set) var setupStep = SetupStep.welcome
    private(set) var recordingReferenceFailure: String?
    var failure: String?
    var connecting: Bool { pairingInProgress || connectionManager.state == .checking }
    let notifications = PhoneNotifications()
    let pairing: PhonePairing
    let tailnet: EmbeddedTailnet

    enum SetupStep: String, Codable { case welcome, connect, voice, device, completed, deferred }

    var isOnboardingIncomplete: Bool {
        setupStep != .completed && setupStep != .deferred
    }

    private struct Runtime {
        var relayTransport: RelayTransport?, mainEndpoint: RoutedBackendEndpoint?, dataEndpoint: RoutedBackendEndpoint?
        var routeCatalog: ConnectionRouteCatalog?, pendingBetterRoute: ConnectionRoute?, latestWatchStatus: WatchStatusObservation?
        var voiceprintRefreshTask: Task<[VoiceprintProfile], Error>?, voiceprintCacheGeneration: UInt64 = 0
        var readingPosition: ChatReadingPosition?, priorityGateGeneration: UInt64 = 0, backgroundInboxReads = 0
        var ancillaryStarted = false, ancillaryContentRefresh: Task<Void, Never>?, foregroundContextSyncTask: Task<Void, Never>?
        var foregroundContextSyncToken = UUID(), foregroundContextSyncRequested = false, contentRefresh: Task<Void, Never>?
        var notificationOpeningUntil: ContinuousClock.Instant?, relayLeftForegroundAt: ContinuousClock.Instant?
        var lastKeyboardDiagUploadAt: ContinuousClock.Instant?, lastKeyboardDiagSignature: String?, keyboardDiagUploadTask: Task<Void, Never>?
    }

    @ObservationIgnored private let archive: ArchiveStore
    @ObservationIgnored private let deviceID: UUID
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let voiceprintCacheWriter = AtomicJSONDiskWriter()
    @ObservationIgnored private(set) var active = false
    @ObservationIgnored private var rt = Runtime()
    @ObservationIgnored private var relayTransport: RelayTransport? {
        get { rt.relayTransport }
        set { rt.relayTransport = newValue }
    }
    var readingPosition: ChatReadingPosition? { rt.readingPosition }
    private var voiceprintCacheFile: URL { directory.appendingPathComponent("voiceprints-cache.json") }
    private static let relayWarmBackgroundThreshold: Duration = .seconds(8)
    private static let fileProtection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]

    @ObservationIgnored private(set) lazy var connectionManager: PhoneMacConnectionManager = PhoneMacConnectionManager(
        canProbe: { [weak self] manual in
            guard let self, let store = self.store, self.desktopClient != nil, !self.pairingInProgress else { return false }
            return manual || store.canContactServer
        },
        probe: { [weak self] trigger in
            guard let self else { throw CancellationError() }
            try await self.probeMac(trigger)
        },
        onFailure: { [weak self] error in self?.macProbeFailed(error) },
        onRestored: { [weak self] in self?.startConnectedServices() },
        onProbeConfirmed: { [weak self] in self?.store?.retryPendingNotificationCatchUp(queueIfInFlight: false) },
        onPathUpdate: { [weak self] path in await self?.handleNetworkPathUpdate(path) },
        checkBetterRoute: { [weak self] in guard let self else { return false }; return await self.preflightBetterRoute() },
        diagnosticContext: { [weak self] in guard let self else { return (nil, false, nil) }; return (self.tailnet.state, self.tailnet.hasPacHealthError, self.tailnet.controlPlaneWarning) }
    )
    @ObservationIgnored lazy var contextDelivery: PhoneContextDelivery = makeContextDelivery()
    @ObservationIgnored private lazy var replyContinuation = PhoneReplyContinuation(
        pending: { [weak self] in self?.store.map { $0.hasActiveTask || $0.waitingForReply || $0.hasPendingOutboxDelivery } ?? false },
        suspend: { [weak self] in self?.suspendTransportIfIdle() }
    )

    func cachedRecordingSummaries(_ revisions: [String]) -> [String: String] { context?.recordingSummaries?.cachedSummaries(for: revisions) ?? [:] }
    func cachedRecordingSummariesByFingerprint(_ fingerprints: [String]) -> [String: String] { context?.recordingSummaries?.cachedSummaries(forFingerprints: fingerprints) ?? [:] }
    func cachedRecordingSummary(for window: TimelineWindow, revision: String, fingerprint: String) -> TimelineCachedSummary? { context?.recordingSummaries?.cachedSummary(for: window, revision: revision, fingerprint: fingerprint) }
    func summarizeRecordings(_ windows: [TimelineWindow]) async throws -> [String: String] { try await context?.recordingSummaries?.summaries(for: windows) ?? [:] }

    var connectedConnectorCount: Int {
        PhoneConnectorsSummary.connectedCount(
            deviceTelemetryEnabled: deviceTelemetry?.enabled == true,
            healthEnabled: health?.enabled == true,
            enabledSourceCount: sources.map { s in PhoneSourceKind.allCases.filter { s.preference($0).enabled }.count } ?? 0,
            remoteSnapshot: connectorsSnapshot
        )
    }

    func updateConnectorsSnapshot(_ snapshot: ConnectorsStatusSnapshot?) {
        connectorsSnapshot = snapshot
    }

    func refreshConnectorsSnapshot() async {
        guard let client = backendDataClient else { return }
        if let fresh = try? await client.connectorsStatus() {
            connectorsSnapshot = fresh
        }
    }

    func updateWatchStatus(_ observation: WatchStatusObservation?) {
        rt.latestWatchStatus = observation
        deviceTelemetry?.updateWatchStatus(observation, expectedLibraryID: archive.libraryInstanceID)
        sources?.ingestWatchLocationAnchor(from: observation, expectedLibraryID: archive.libraryInstanceID)
    }

    func watchStatusDiagnosticsSummary(now: Date = Date()) -> [String: String] {
        var out: [String: String] = [:]
        if let label = watchPeerStateLabel?() { out["watch_peer_state"] = label }
        guard let obs = rt.latestWatchStatus, case .watch(let w) = obs.snapshot.payload else { out["watch_status_present"] = "false"; return out }
        let ref = obs.observedAt ?? obs.snapshot.sampledAt
        out.merge([
            "watch_status_present": "true", "watch_status_restored": obs.restored ? "true" : "false",
            "watch_source_build": obs.snapshot.sourceBuild,
            "watch_capture_activity": w.activity.rawValue, "watch_pending_chunks": String(w.pendingChunkCount),
            "watch_pending_bytes": String(w.pendingBytes), "watch_captured_duration_s": String(Int(w.capturedDuration.rounded())),
            "watch_sealed_duration_s": String(Int(w.sealedDuration.rounded())),
            "watch_status_age_s": String(max(0, Int(now.timeIntervalSince(ref).rounded()))),
        ]) { _, new in new }
        if let bat = w.batteryLevel { out["watch_battery_pct"] = String(Int((bat * 100.0).rounded())) }
        if let lp = w.lowPowerMode { out["watch_low_power_mode"] = lp ? "true" : "false" }
        if let route = w.syncRoute { out["watch_sync_route"] = route }
        if let reachable = w.wcReachable { out["watch_wc_reachable"] = reachable ? "true" : "false" }
        if let outstanding = w.outstandingFileCount { out["watch_outstanding_files"] = String(outstanding) }
        if let stalled = w.fallbackQueueStalled { out["watch_fallback_stalled"] = stalled ? "true" : "false" }
        if let hasLocalSync = w.hasLocalSyncEndpoint { out["watch_has_local_sync"] = hasLocalSync ? "true" : "false" }
        return out
    }

    private func makeContextDelivery() -> PhoneContextDelivery {
        PhoneContextDelivery(
            needsDelivery: { [weak self] in
                guard let self, self.store?.canContactServer != false else { return false }
                return self.store?.hasPendingOutboxDelivery == true
                    || self.hasPendingAudioUpload?() == true
                    || self.context?.needsDelivery == true
                    || self.context?.needsIllustrationRefresh == true
                    || self.interestReading.hasPendingMutations
            }, deliver: { [weak self] in
                guard let self else { throw CancellationError() }
                if self.connection?.network == "tailscale", !self.active || self.tailnet.state != "Running" {
                    self.tailnet.resumeForForeground(peer: self.connection?.baseURL.host)
                }
                if let store = self.store, store.hasPendingOutboxDelivery, !self.active { try await store.deliverPendingInBackground() }
                guard !self.active, self.context != nil else { return }
                do { try await self.onAudioRelayCycle?(self.contextDelivery.currentPassDeadline) }
                catch { if case AgentClientError.http(401, _, _, _) = error { self.store?.recordConnectionFailure(error) }; throw error }
                guard !self.active else { return }
                try await self.runContextSyncPass()
                guard !self.active else { return }
                await self.piggybackSituationalContextAfterDelivery()
            }, prepare: {}, suspend: { [weak self] in self?.suspendTransportIfIdle() },
            cancel: { [weak self] in
                guard let self else { return }
                guard !self.active else { return }
                self.onAudioRelayCancel?(); self.context?.cancelSynchronization()
                self.lifeIllustrations.cancelSynchronization(); self.store?.cancelBackgroundOutboxDelivery()
            }, schedule: { [weak self] pending in
                guard let self else { return }
                let urgent = self.store?.hasPendingOutboxDelivery == true || self.hasPendingAudioUpload?() == true
                    || self.context?.needsDelivery == true || self.lifeIllustrations.error != nil
                    || self.context?.hasUnfinishedIllustrationDownload == true
                    || self.lifeIllustrations.settings.pendingCount > 0 || self.interestReading.hasPendingMutations
                PhoneContextDeliveryScheduler.schedule(pending: pending, minimumDelay: urgent ? 5 * 60 : 15 * 60)
            })
    }

    init(directory: URL, archive: ArchiveStore, deviceID: UUID) throws {
        self.archive = archive; self.deviceID = deviceID; self.directory = directory
        lifeIllustrations = LifeIllustrationStore(directory: directory.appendingPathComponent("life-illustrations"))
        interestReading = InterestReadingStore(directory: directory.appendingPathComponent("interest-reading"))
        space = SpaceStore(cacheDirectory: directory.appendingPathComponent("space"))
        tailnet = EmbeddedTailnet(directory: directory.appendingPathComponent("tailscale"), device: "phone")
        tailnet.usesExternalPathMonitor = true
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: Self.fileProtection)
        try? FileManager.default.setAttributes(Self.fileProtection, ofItemAtPath: directory.path)
        if let raw = try? Data(contentsOf: directory.appendingPathComponent("voiceprints-cache.json")),
           let decoded = try? JSONDecoder().decode([VoiceprintProfile].self, from: raw) {
            cachedVoiceprintProfiles = decoded; hasLoadedVoiceprintProfiles = !decoded.isEmpty
        }
        pairing = try PhonePairing(directory: directory)
        notifications.agent = self
        tailnet.onTransportReset = { [weak self] in
            guard self?.connection?.network == "tailscale" else { return }
            self?.store?.markCurrentSubscriptionStale(); self?.store?.noteTransportRecovery()
        }
        let setupFile = directory.appendingPathComponent("onboarding.json")
        let connFile = directory.appendingPathComponent("connection.json")
        if FileManager.default.fileExists(atPath: setupFile.path) {
            setupStep = try JSONDecoder().decode(SetupStep.self, from: Data(contentsOf: setupFile))
            try? FileManager.default.setAttributes(Self.fileProtection, ofItemAtPath: setupFile.path)
        } else if FileManager.default.fileExists(atPath: connFile.path) { setupStep = .completed }

        if FileManager.default.fileExists(atPath: connFile.path) {
            connection = try JSONDecoder().decode(AgentConnection.self, from: Data(contentsOf: connFile))
            try? FileManager.default.setAttributes(Self.fileProtection, ofItemAtPath: connFile.path)
            do {
                if let connection {
                    let key = try Self.readKey(connection.instanceID)
                    let restored = try makeTransportServices(connection, key: key, existingStore: nil)
                    applyBuiltServices(restored.tasks, restored.services)
                    if let obs = rt.latestWatchStatus {
                        restored.services.telemetry?.updateWatchStatus(obs, expectedLibraryID: archive.libraryInstanceID)
                        restored.services.sources?.ingestWatchLocationAnchor(from: obs, expectedLibraryID: archive.libraryInstanceID)
                    }
                    rt.routeCatalog = ConnectionRouteCatalog(primary: connection.primaryRoute, alternates: connection.alternateRoutes ?? [])
                    connectionManager.activeRouteKind = connection.primaryRoute.kind
                    if !restored.tasks.canContactServer { connectionManager.reset(authenticationRequired: true) }
                    if let pending = pairing.pending, pending.invitation.canReuseCredential(from: connection), pending.credential == key {
                        try? pairing.clear()
                        if setupStep == .connect { advanceSetup(backendDataClient != nil ? .voice : .device) }
                    }
                }
            } catch { failure = error.localizedDescription }
        }
        // Recover cleanly if a previous launch saved `.voice` / `.device` without an active connection/store.
        if (setupStep == .voice || setupStep == .device), store == nil {
            setupStep = .connect
        }
    }

    private func applyBuiltServices(_ tasks: RemoteTaskStore, _ s: TransportServices) {
        store = tasks; context = s.sync; deviceTelemetry = s.telemetry; health = s.health; sources = s.sources
        relayTransport = s.relay; rt.mainEndpoint = s.mainEndpoint; rt.dataEndpoint = s.dataEndpoint
        desktopClient = s.desktop; backendDataClient = s.dataClient; speechStatus = s.speechStatus
    }

    private func writeProtected<T: Encodable>(_ value: T, to fileName: String) throws {
        try JSONEncoder().encode(value).write(to: directory.appendingPathComponent(fileName), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    @discardableResult
    func connect(configuration: String, credential: String, requestConfiguration: URLSessionConfiguration = .ephemeral) async -> Bool {
        guard !pairingInProgress else { return false }
        connectionManager.reset(); pairingInProgress = true; defer { pairingInProgress = false }
        var reusableProbeRelay: RelayTransport?
        do {
            let decoded = try JSONDecoder().decode(AgentConnection.self, from: Data(configuration.utf8))
            guard connection == nil || connection?.hasSameIdentity(as: decoded) == true else { throw ConnectionError.identityChanged }
            let proposed: AgentConnection = {
                guard let existing = connection else { return decoded }
                var alts = decoded.alternateRoutes ?? []
                for prev in existing.allRoutes where prev.id != decoded.primaryRoute.id && !alts.contains(where: { $0.id == prev.id }) { alts.append(prev) }
                return AgentConnection(workspaceID: decoded.workspaceID, assistantID: decoded.assistantID, instanceID: decoded.instanceID,
                                       baseURL: decoded.baseURL, dataURL: decoded.dataURL, network: decoded.network, relayCode: decoded.relayCode,
                                       alternateRoutes: alts.isEmpty ? nil : Array(alts.prefix(4)))
            }()
            let key = credential.trimmingCharacters(in: .whitespacesAndNewlines)
            let route = try transport(for: proposed); reusableProbeRelay = route as? RelayTransport
            let client = try AgentClient(baseURL: proposed.baseURL, credential: key, assistantID: proposed.assistantID, configuration: requestConfiguration, transport: route)
            let caps = try await client.capabilities()
            guard caps.features.runSubmission == true, caps.features.runsIdempotency?.durable == true, let dataURL = proposed.dataURL else { throw ConnectionError.unsupported }
            let ctxStatus = try await AgentClient(baseURL: dataURL, credential: key, assistantID: proposed.assistantID, configuration: requestConfiguration, transport: route).contextStatus()
            guard ctxStatus.workspaceId == proposed.workspaceID, ctxStatus.sourceSync, ctxStatus.memoryWriter == "SuperAgent" else { throw ConnectionError.identityChanged }

            let prevKey = try? Self.readKey(proposed.instanceID)
            let connFile = directory.appendingPathComponent("connection.json"), prevConnData = try? Data(contentsOf: connFile)
            try Self.writeKey(key, id: proposed.instanceID)
            do { try writeProtected(proposed, to: "connection.json") }
            catch { if let prevKey { try? Self.writeKey(prevKey, id: proposed.instanceID) } else { Self.deleteKey(id: proposed.instanceID) }; throw error }

            let prevStore = store, prevConn = connection
            stopTransientTasks(); connectionManager.reset(clearHistory: true); rt.ancillaryStarted = false; contextDelivery.expire()
            lifeIllustrations.stopPolling(); lifeIllustrations.cancelSynchronization()
            prevStore?.background(); context?.background(); deviceTelemetry?.background(); health?.background(); sources?.background()

            var built: (tasks: RemoteTaskStore, services: TransportServices)?
            do {
                reusableProbeRelay = nil
                let result = try makeTransportServices(proposed, key: key, existingStore: nil, reusedTransport: route, configuration: requestConfiguration)
                built = result
                if prevConn?.network != proposed.network || prevConn?.baseURL != proposed.baseURL { try result.services.sync.allowSourceDeliveryRetry() }
            } catch {
                if let built { built.tasks.retire(); if let r = built.services.relay { Task { await r.suspend() } } }
                if let prevKey { try? Self.writeKey(prevKey, id: proposed.instanceID) } else { Self.deleteKey(id: proposed.instanceID) }
                if let prevConnData { try? prevConnData.write(to: connFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) } else { try? FileManager.default.removeItem(at: connFile) }
                if let prevConn {
                    if let dc = desktopClient {
                        interestReading.configure(client: dc, scope: prevConn.workspaceID.uuidString)
                        space.configure(client: dc, scope: prevConn.workspaceID.uuidString)
                    }
                    if let bd = backendDataClient { lifeIllustrations.configure(client: bd, scope: prevConn.workspaceID.uuidString) }
                } else { interestReading.invalidate(); space.invalidate(); lifeIllustrations.invalidateSupport() }
                if active, prevStore?.canContactServer == true { prevStore?.foreground(); context?.foreground(); pairingInProgress = false; connectionManager.request(.foreground) }
                throw error
            }
            guard let restored = built else { return false }
            prevStore?.retire()
            let prevRelay = relayTransport; Task { await prevRelay?.suspend() }
            connection = proposed; connectorsSnapshot = nil; applyBuiltServices(restored.tasks, restored.services); failure = nil; rt.pendingBetterRoute = nil
            rt.routeCatalog = ConnectionRouteCatalog(primary: proposed.primaryRoute, alternates: proposed.alternateRoutes ?? [])
            connectionManager.activeRouteKind = proposed.primaryRoute.kind; desktopClientID = UUID()
            notifications.start(); pairingInProgress = false
            if active { connectionManager.request(.foreground) }
            onSummariesChanged?(); sourcesChanged()
            return true
        } catch {
            if let r = reusableProbeRelay { await r.suspend() }
            failure = AgentTransportFailure.isTransient(error) ? String(localized: "暂时无法连接 Mac，请重试，无需重新扫码。") : error.localizedDescription
            return false
        }
    }

    func advanceSetup(_ step: SetupStep) {
        do { try writeProtected(step, to: "onboarding.json"); setupStep = step }
        catch { failure = error.localizedDescription }
    }

    func pairingCredential(for invitation: PairingInvitation) throws -> String? {
        guard let connection, invitation.canReuseCredential(from: connection) else { return nil }
        return try Self.readKey(connection.instanceID)
    }

    private func stopTransientTasks() {
        rt.contentRefresh?.cancel(); rt.ancillaryContentRefresh?.cancel(); rt.ancillaryContentRefresh = nil
        cancelForegroundContextSync(); onAudioRelayCancel?()
    }

    private func runContextSyncPass() async throws {
        guard let context else { return }
        if context.needsDelivery { try await context.synchronize(includeMemories: false) }
        func handleAuth(_ err: Error) throws -> Never {
            if case AgentClientError.http(401, _, _, _) = err { store?.recordConnectionFailure(err) }
            throw err
        }
        if interestReading.hasPendingMutations { do { try await interestReading.synchronizePendingMutations() } catch { try handleAuth(error) } }
        let rev = context.sourceChangeRevision
        do { try context.requestIllustrationRefresh(); try await lifeIllustrations.synchronize(); try context.didRefreshIllustrations(enabled: lifeIllustrations.settings.enabled, sourceRevision: rev) }
        catch { try handleAuth(error) }
    }

    private func requestForegroundContextSync() {
        guard active, store?.canContactServer != false, context != nil else { return }
        rt.foregroundContextSyncRequested = true
        guard rt.foregroundContextSyncTask == nil else { return }
        let token = UUID(); rt.foregroundContextSyncToken = token
        rt.foregroundContextSyncTask = Task(priority: .utility) { [weak self] in
            defer { if self?.rt.foregroundContextSyncToken == token { self?.rt.foregroundContextSyncTask = nil } }
            while let self, self.active, self.rt.foregroundContextSyncRequested, !Task.isCancelled {
                self.rt.foregroundContextSyncRequested = false
                do { try await self.runContextSyncPass() } catch { if Task.isCancelled || !self.active { return }; break }
            }
        }
    }

    private func cancelForegroundContextSync() {
        rt.foregroundContextSyncToken = UUID(); rt.foregroundContextSyncRequested = false
        rt.foregroundContextSyncTask?.cancel(); rt.foregroundContextSyncTask = nil
    }

    func reconnect() async {
        let restored = connectionManager.restorationCount
        guard let store, let task = connectionManager.request(.manual) else { return }
        await task.value
        guard !Task.isCancelled, self.store === store, connectionManager.state == .ready else { return }
        if restored == connectionManager.restorationCount { refreshConnectedContent() }
        do { try context?.allowSourceDeliveryRetry(); if active { requestForegroundContextSync() } else { contextDelivery.request() } }
        catch { failure = error.localizedDescription }
    }

    private func setFailure(_ value: String?) { if failure != value { failure = value } }

    private func macProbeFailed(_ error: Error) {
        tailnet.diagnostics.recordLink("recovery", "failed", details: connectionManager.traceIDs, error: error)
        store?.recordConnectionFailure(error)
        setFailure(AgentTransportFailure.isTransient(error) ? String(localized: "暂时无法连接 Mac，正在自动重连…") : error.localizedDescription)
    }

    private struct PairIdentityResponse: Decodable {
        let application: String?, instanceID: UUID?
        enum CodingKeys: String, CodingKey { case application, instanceID = "instance_id" }
    }

    private func probeMac(_ trigger: PhoneMacConnectionManager.Trigger) async throws {
        guard let connection, let store, let client = desktopClient else { throw CancellationError() }
        let sync = context; setFailure(nil)
        var trace = connectionManager.traceIDs; trace["trigger"] = trigger.rawValue
        tailnet.diagnostics.recordLink("recovery", "started", details: trace)

        if trigger == .betterRoute, let candidate = rt.pendingBetterRoute {
            rt.pendingBetterRoute = nil
            if candidate.id != connection.primaryRoute.id, candidate.kind < connection.primaryRoute.kind,
               await promoteToBetterRoute(candidate, from: connection, timeout: connectionManager.probeTimeout(for: .betterRoute, tailnetCold: candidate.network == "tailscale" && tailnet.state != "Running")) {
                return
            }
        }
        if connection.network == "tailscale" {
            if trigger == .manual { await tailnet.recoverTransport(peer: connection.baseURL.host) }
            else if trigger != .requestFailure && tailnet.state != "Running" { try? await tailnet.start() }
            try Task.checkCancellation()
        } else if connection.network == "relay", trigger == .manual {
            store.markCurrentSubscriptionStale(); store.noteTransportRecovery()
            await relayTransport?.resetConnection(); try Task.checkCancellation()
        }
        guard self.store === store else { throw CancellationError() }
        if active, store.canContactServer { store.foreground() }
        let timeout = connectionManager.probeTimeout(for: trigger, tailnetCold: connection.network == "tailscale" && tailnet.state != "Running")
        let confirmationsBefore = connectionManager.confirmations
        let capabilities: AgentCapabilities
        do {
            capabilities = try await Self.probeCapabilities(client, timeout: timeout)
        } catch {
            if connectionManager.confirmations != confirmationsBefore && connectionManager.state == .ready { throw error }
            let effectiveError: Error = (!Task.isCancelled && AgentTransportFailure.isCancelled(error)) ? URLError(.networkConnectionLost) : error
            if !Task.isCancelled, AgentTransportFailure.isSocketOrLinkFailure(effectiveError) {
                if connection.network == "tailscale" { tailnet.recordProbeFailure(effectiveError, lane: .interactive) }
                else if connection.network == "relay" { store.markCurrentSubscriptionStale(); store.noteTransportRecovery(); await relayTransport?.resetConnection() }
            }
            if !Task.isCancelled, AgentTransportFailure.isTransient(effectiveError), (rt.routeCatalog?.routes.count ?? 0) > 1,
               await failoverToAlternateRoute(from: connection, trigger: trigger) { return }
            throw effectiveError
        }
        try Task.checkCancellation()
        guard self.store === store else { throw CancellationError() }
        applyConnectionMetadata(capabilities.momoConnection)
        if !store.canContactServer {
            store.resumeAfterCredentialVerification(); sync?.resumeAfterCredentialVerification()
            if active { store.foreground(); sync?.foreground() }
        }
    }

    private func applyConnectionMetadata(_ meta: AgentCapabilities.ConnectionMetadata?) {
        guard let meta else { return }
        connectionManager.recordHostStall(meta.lastStall)
        if connectionManager.recordRuntimeEpoch(meta.runtimeEpoch) {
            store?.markCurrentSubscriptionStale()
            tailnet.diagnostics.recordLink("recovery", "runtime-epoch-changed", details: connectionManager.traceIDs)
        }
        let reported = meta.directEndpoints ?? []
        if (!reported.isEmpty || meta.backupRelayEnabled != nil), let current = connection,
           rt.routeCatalog?.learn(reported, reconcile: true, backupRelayEnabled: meta.backupRelayEnabled, preserving: current.primaryRoute.id) == true,
           let catalog = rt.routeCatalog {
            let alts = catalog.routes.filter { $0.id != current.primaryRoute.id }
            let updatedAlts = alts.isEmpty ? nil : Array(alts.prefix(4))
            if updatedAlts != current.alternateRoutes {
                let updated = AgentConnection(workspaceID: current.workspaceID, assistantID: current.assistantID, instanceID: current.instanceID,
                                              baseURL: current.baseURL, dataURL: current.dataURL, network: current.network, relayCode: current.relayCode, alternateRoutes: updatedAlts)
                connection = updated; try? writeProtected(updated, to: "connection.json")
            }
        }
    }

    private func handleNetworkPathUpdate(_ path: NWPath) async {
        rt.routeCatalog?.resetSilentBackoff()
        let routeChanged = await tailnet.handleNetworkPathUpdate(path)
        if routeChanged || path.status != .satisfied {
            store?.markCurrentSubscriptionStale(); store?.noteTransportRecovery()
            await relayTransport?.handleNetworkPathChange(shouldReset: true)
        }
    }

    private func probeRouteIdentity(_ candidate: ConnectionRoute, expectedInstanceID: UUID) async -> Bool {
        var req = URLRequest(url: candidate.baseURL.appendingPathComponent("pair/identity"))
        req.timeoutInterval = 3.0; req.cachePolicy = .reloadIgnoringLocalCacheData
        func readStream(_ stream: AgentByteStream) async -> Bool {
            defer { stream.cancel() }
            guard stream.status == 200 else { return false }
            var data = Data()
            do { for try await chunk in stream.chunks { if data.count + chunk.count > 16 * 1024 { break }; data.append(chunk) } } catch {}
            return Self.matchesPairedIdentityData(data, expected: expectedInstanceID)
        }
        if candidate.network == "tailscale" {
            if tailnet.state != "Running" { try? await tailnet.start() }
            guard let s = try? await tailnet.openDirectByteStream(req, lane: .interactive, allowHedge: false, timeoutMs: 4_000) else { return false }
            return await readStream(s)
        } else if candidate.network == "relay" {
            guard let code = candidate.relayCode, let r = try? RelayTransport(endpoint: candidate.baseURL, code: code) else { return false }
            defer { Task { await r.suspend() } }
            guard let s = try? await r.open(req) else { return false }
            return await readStream(s)
        } else {
            guard candidate.keepsItsHost else { return false }
            let cfg = URLSessionConfiguration.ephemeral; cfg.timeoutIntervalForRequest = 2.5
            let sess = URLSession(configuration: cfg); defer { sess.invalidateAndCancel() }
            guard let (data, resp) = try? await sess.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200 else { return false }
            return Self.matchesPairedIdentityData(data, expected: expectedInstanceID)
        }
    }

    private func preflightBetterRoute() async -> Bool {
        guard let connection, var catalog = rt.routeCatalog else { return false }
        for candidate in catalog.eligibleBetterRoutes(than: connection.primaryRoute.id) where candidate.keepsItsHost || candidate.network == "relay" {
            if await probeRouteIdentity(candidate, expectedInstanceID: connection.instanceID) {
                catalog.markRouteResponsive(candidate.id); rt.routeCatalog = catalog; rt.pendingBetterRoute = candidate; return true
            }
            catalog.markRouteSilent(candidate.id); rt.routeCatalog = catalog
        }
        return false
    }

    private func failoverToAlternateRoute(from currentConnection: AgentConnection, trigger: PhoneMacConnectionManager.Trigger) async -> Bool {
        guard !pairingInProgress else { return false }
        let alternates = rt.routeCatalog?.eligibleFailoverRoutes(excluding: currentConnection.primaryRoute.id, includeSilent: trigger == .manual)
            ?? currentConnection.allRoutes.filter { $0.id != currentConnection.primaryRoute.id && ($0.keepsItsHost || $0.network == "relay") }
        guard !alternates.isEmpty else { return false }
        let chosen: ConnectionRoute
        if alternates.count == 1 { chosen = alternates[0] }
        else {
            final class Box: @unchecked Sendable {
                private let lock = NSLock(); private var ids = Set<String>()
                func add(_ id: String) { lock.withLock { _ = ids.insert(id) } }
                func has(_ id: String) -> Bool { lock.withLock { ids.contains(id) } }
            }
            let answered = Box(), expectedID = currentConnection.instanceID
            guard let winner = await ConnectionRouteRacer.selectRoute(from: alternates, headStart: .milliseconds(500), check: { [weak self] c in
                guard let self, await self.probeRouteIdentity(c, expectedInstanceID: expectedID) else { return .silent }
                answered.add(c.id); return .answered
            }), answered.has(winner.id) else { return false }
            chosen = winner
        }
        return await switchRoute(to: chosen, from: currentConnection, timeout: .seconds(6), reason: "failover-route-switched", markBetterRouteCooldownOnFailure: false)
    }

    private nonisolated static func matchesPairedIdentityData(_ data: Data, expected: UUID) -> Bool {
        (try? JSONDecoder().decode(PairIdentityResponse.self, from: data)).map { $0.application == "MoMoAgent" && $0.instanceID == expected } ?? false
    }

    private func promoteToBetterRoute(_ candidate: ConnectionRoute, from currentConnection: AgentConnection, timeout: Duration) async -> Bool {
        await switchRoute(to: candidate, from: currentConnection, timeout: timeout, reason: "better-route-promoted", markBetterRouteCooldownOnFailure: true)
    }

    private func switchRoute(to candidate: ConnectionRoute, from current: AgentConnection, timeout: Duration,
                             reason: String, markBetterRouteCooldownOnFailure: Bool) async -> Bool {
        let originalStore = self.store
        guard !pairingInProgress, originalStore != nil else { return false }
        var candidateTransport: (any AgentTransport)?
        do {
            let key = try Self.readKey(current.instanceID)
            var alts = rt.routeCatalog?.routes ?? current.allRoutes
            if !alts.contains(where: { $0.id == current.primaryRoute.id }) { alts.append(current.primaryRoute) }
            alts.removeAll { $0.id == candidate.id }
            let promoted = AgentConnection(workspaceID: current.workspaceID, assistantID: current.assistantID, instanceID: current.instanceID,
                                           baseURL: candidate.baseURL, dataURL: candidate.dataURL ?? candidate.baseURL.appendingPathComponent("context"),
                                           network: candidate.network, relayCode: candidate.relayCode, alternateRoutes: alts.isEmpty ? nil : alts)
            if promoted.network == "tailscale" { tailnet.resumeForForeground(peer: promoted.baseURL.host); try Task.checkCancellation() }
            let routeTransport = try transport(for: promoted); candidateTransport = routeTransport
            let caps = try await Self.probeCapabilities(
                try AgentClient(baseURL: promoted.baseURL, credential: key, assistantID: promoted.assistantID, configuration: .ephemeral, transport: routeTransport),
                timeout: timeout)
            try Task.checkCancellation()
            guard caps.features.runSubmission == true else { throw ConnectionError.unsupported }
            guard !Task.isCancelled, !pairingInProgress, let existingStore = self.store, existingStore === originalStore,
                  let mainEndpoint = rt.mainEndpoint, let existingMainClient = self.desktopClient else {
                if let r = candidateTransport as? RelayTransport { await r.suspend(); candidateTransport = nil }
                return false
            }
            stopTransientTasks(); contextDelivery.expire()
            let reused = candidateTransport; candidateTransport = nil
            let explicitTransport: (any AgentTransport)?
            do { explicitTransport = try reused ?? transport(for: promoted) }
            catch { if let r = reused as? RelayTransport { Task { await r.suspend() } }; throw error }
            let newRelay = explicitTransport as? RelayTransport, prevMain = mainEndpoint.route, prevData = rt.dataEndpoint?.route
            do {
                try mainEndpoint.update(baseURL: promoted.baseURL, transport: explicitTransport)
                if let dataEndpoint = rt.dataEndpoint, let dURL = promoted.dataURL { try dataEndpoint.update(baseURL: dURL, transport: explicitTransport) }
                try existingStore.rebindConnection(promoted, client: existingMainClient)
            } catch {
                try? mainEndpoint.update(baseURL: prevMain.baseURL, transport: prevMain.transport)
                if let dataEndpoint = rt.dataEndpoint, let prevData { try? dataEndpoint.update(baseURL: prevData.baseURL, transport: prevData.transport) }
                if let newRelay { Task { await newRelay.suspend() } }
                throw error
            }
            if current.network == "relay" && promoted.network != "relay" { try? context?.allowSourceDeliveryRetry() }
            try? writeProtected(promoted, to: "connection.json")
            let prevRelay = relayTransport; Task { await prevRelay?.suspend() }
            connection = promoted; relayTransport = newRelay; setFailure(nil)
            rt.routeCatalog = (rt.routeCatalog ?? ConnectionRouteCatalog(primary: promoted.primaryRoute, alternates: promoted.alternateRoutes ?? [])).promoting(promoted.primaryRoute)
            connectionManager.activeRouteKind = promoted.primaryRoute.kind; applyConnectionMetadata(caps.momoConnection)
            if active, existingStore.canContactServer {
                existingStore.foreground()
                if rt.ancillaryStarted { requestForegroundContextSync(); uploadKeyboardDiagnosticsIfNeeded() }
            }
            connectionManager.markRoutePromoted()
            var details = connectionManager.traceIDs; details["route"] = promoted.primaryRoute.kind.displayName
            tailnet.diagnostics.recordLink("recovery", reason, details: details)
            context?.recordingSummaries?.resetCompletedFeedAvailability(); onSummariesChanged?()
            return true
        } catch {
            if let r = candidateTransport as? RelayTransport { await r.suspend() }
            if !Task.isCancelled {
                if markBetterRouteCooldownOnFailure { rt.routeCatalog?.markBetterRouteFailed(candidate.id) } else { rt.routeCatalog?.markRouteSilent(candidate.id) }
                var details = connectionManager.traceIDs; details["candidate"] = candidate.kind.displayName
                tailnet.diagnostics.recordLink("recovery", markBetterRouteCooldownOnFailure ? "better-route-failed" : "failover-route-failed", details: details, error: error)
            }
            return false
        }
    }

    private func handleResourceInvalidated(_ domain: ConversationDomainResource) {
        guard active, store?.canContactServer != false else { return }
        switch domain {
        case .illustrations: lifeIllustrations.requestRefresh(minimumInterval: 0)
        case .memories:
            learnedPreferencesRefreshToken &+= 1
            Task { [weak self] in
                await self?.context?.refreshMemories(minimumInterval: 0)
                if let memories = self?.context?.memories {
                    self?.memoryProjection.prewarm(memories: memories)
                }
                await self?.space.refreshProfilePreferences(minimumInterval: 0, force: true)
            }
        case .space:
            space.handleRemoteSpaceChanged(originOpID: nil, etag: nil)
        case .chatFeedback, .scheduledTasks, .works: break
        case .summaries:
            context?.recordingSummaries?.requestRefresh()
            Task { [weak sync = context] in await sync?.recordingSummaries?.syncCompletedSummaries(minimumInterval: 0) }
            onRemoteSummariesInvalidated?()
        case .today: Task { [weak self] in await self?.interestReading.refresh(minimumInterval: 0) }
        case .transcripts: onRemoteTranscriptsInvalidated?()
        case .voiceprints: Task { [weak self] in _ = try? await self?.refreshVoiceprintProfiles(compact: true, timeout: 15) }
        }
    }

    private var isForegroundOrOpeningNotification: Bool { active || (rt.notificationOpeningUntil.map { .now < $0 } ?? false) }
    private func setPriorityGate(_ shouldGate: Bool) {
        rt.priorityGateGeneration &+= 1
        let gen = rt.priorityGateGeneration, gate = tailnet.priorityGate
        Task { await gate.setForegroundChatSyncActive(shouldGate, generation: gen) }
    }
    private func syncPriorityGate() { setPriorityGate(isForegroundOrOpeningNotification && (store?.hasPendingForegroundChatSync == true)) }
    private func connectionConfirmed(_ confirmedStore: RemoteTaskStore) { guard store === confirmedStore else { return }; syncPriorityGate(); connectionManager.confirmed() }

    private func startConnectedServices() {
        setFailure(nil); syncPriorityGate()
        tailnet.diagnostics.recordLink("recovery", "authenticated", details: connectionManager.traceIDs)
        notifications.foreground()
        store?.retryPendingNotificationCatchUp(queueIfInFlight: true, supersedeInFlight: true)
        refreshChatContent()
        if !rt.ancillaryStarted {
            rt.ancillaryStarted = true
            if active, store?.canContactServer == true { context?.foreground() }
            deviceTelemetry?.foreground(); health?.foreground(); sources?.foreground()
            lifeIllustrations.startPolling()
            requestForegroundContextSync()
        }
        refreshAncillaryConnectedContent()
        context?.recordingSummaries?.resetCompletedFeedAvailability()
        Task { [weak sync = context] in await sync?.recordingSummaries?.syncCompletedSummaries(minimumInterval: 30) }
        onRemoteSummariesInvalidated?(); uploadKeyboardDiagnosticsIfNeeded()
        Task { [weak self] in _ = try? await self?.refreshVoiceprintProfiles(compact: true, timeout: 15) }
        if let s = store, !s.scheduledTasksLoaded, s.canContactServer { Task { @MainActor [weak s] in _ = try? await s?.refreshScheduledTasks() } }
        onConnectionConfirmed?()
    }

    @discardableResult
    func refreshVoiceprintProfiles(compact: Bool = true, timeout: TimeInterval = 15) async throws -> [VoiceprintProfile] {
        guard let client = backendDataClient else { return cachedVoiceprintProfiles }
        if let existing = rt.voiceprintRefreshTask { return try await existing.value }
        let task = Task { try await client.voiceprintProfiles(compact: compact, timeout: timeout) }
        rt.voiceprintRefreshTask = task; defer { rt.voiceprintRefreshTask = nil }
        let fresh = try await task.value; storeVoiceprintProfilesCache(fresh); return fresh
    }

    func upsertCachedVoiceprintProfile(_ profile: VoiceprintProfile) {
        var u = cachedVoiceprintProfiles
        if let idx = u.firstIndex(where: { $0.id == profile.id }) { u[idx] = profile } else { u.append(profile) }
        storeVoiceprintProfilesCache(u)
    }

    func applyOptimisticVoiceprintProfile(name: String, isOwner: Bool) {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if isOwner ? cachedVoiceprintProfiles.contains(where: \.isOwner) : cachedVoiceprintProfiles.contains(where: { $0.name.caseInsensitiveCompare(t) == .orderedSame }) { return }
        var u = cachedVoiceprintProfiles
        let placeholder = VoiceprintProfile(id: "optimistic-\(UUID().uuidString.lowercased())", name: t, isOwner: isOwner)
        if isOwner { u.insert(placeholder, at: 0) } else { u.append(placeholder) }
        storeVoiceprintProfilesCache(u)
    }

    func removeCachedVoiceprintProfile(id: String) { var u = cachedVoiceprintProfiles; u.removeAll { $0.id == id }; storeVoiceprintProfilesCache(u) }

    private func storeVoiceprintProfilesCache(_ profiles: [VoiceprintProfile]) {
        cachedVoiceprintProfiles = profiles; hasLoadedVoiceprintProfiles = true; rt.voiceprintCacheGeneration &+= 1
        let gen = rt.voiceprintCacheGeneration, url = voiceprintCacheFile, writer = voiceprintCacheWriter
        Task.detached(priority: .utility) { try? await writer.write(profiles, generation: gen, to: url) }
    }

    private func refreshChatContent() {
        rt.contentRefresh?.cancel()
        rt.contentRefresh = Task { [weak store] in guard let store, !Task.isCancelled else { return }; await store.retryConnection(ifNeeded: true) }
    }

    func prewarmMemoryProjection(memories: [ContextMemory]) {
        memoryProjection.prewarm(memories: memories)
    }

    private func handleSpaceResourceChanged(originOpID: String?, etag: String?) {
        guard active, store?.canContactServer != false else { return }
        space.handleRemoteSpaceChanged(originOpID: originOpID, etag: etag)
    }

    private func refreshAncillaryConnectedContent() {
        rt.ancillaryContentRefresh?.cancel()
        rt.ancillaryContentRefresh = Task { [weak self, weak sync = context, weak reading = interestReading, weak space = space] in
            guard !Task.isCancelled else { return }
            async let m: Void = sync?.refreshMemories() ?? ()
            async let i: Void = reading?.refresh(minimumInterval: 60) ?? ()
            async let s: Void = space?.refresh(minimumInterval: 120) ?? ()
            async let p: Void = space?.refreshProfilePreferences(minimumInterval: 60) ?? ()
            await m; await i; await s; await p
            if let memories = sync?.memories, !memories.isEmpty {
                self?.memoryProjection.prewarm(memories: memories)
            }
        }
    }

    private func refreshConnectedContent() { refreshChatContent(); refreshAncillaryConnectedContent(); uploadKeyboardDiagnosticsIfNeeded() }
    private func hasBackgroundBudget(_ minSec: TimeInterval) -> Bool { UIApplication.shared.applicationState != .background || UIApplication.shared.backgroundTimeRemaining >= minSec }

    private func piggybackSituationalContextAfterDelivery() async {
        guard !Task.isCancelled, store?.canContactServer != false else { return }
        if hasBackgroundBudget(4), let t = deviceTelemetry, t.shouldRefreshOpportunistically(minimumInterval: 300) { await t.refresh() }
        guard !Task.isCancelled, store?.canContactServer != false else { return }
        if hasBackgroundBudget(8), let h = health, h.shouldRefreshOpportunistically(minimumInterval: 900) { await h.refresh(skipIfUnchanged: true) }
        guard !Task.isCancelled, store?.canContactServer != false else { return }
        if hasBackgroundBudget(4), let s = context?.recordingSummaries { await s.syncCompletedSummaries(minimumInterval: 60, quickBackground: true) }
        guard !Task.isCancelled, store?.canContactServer != false else { return }
        if hasBackgroundBudget(8), let src = sources { await src.refreshOpportunistically(minimumInterval: 900) }
    }

    private nonisolated static func probeCapabilities(_ client: AgentClient, timeout: Duration) async throws -> AgentCapabilities {
        try await withThrowingTaskGroup(of: AgentCapabilities.self) { g in
            g.addTask { try await client.capabilities() }
            g.addTask { try await Task.sleep(for: timeout); throw URLError(.timedOut) }
            defer { g.cancelAll() }
            guard let res = try await g.next() else { throw URLError(.timedOut) }
            return res
        }
    }

    private func markStaleRelayAfterBackgroundIfNeeded() {
        guard let leftAt = rt.relayLeftForegroundAt else { return }
        rt.relayLeftForegroundAt = nil
        if leftAt.duration(to: .now) >= Self.relayWarmBackgroundThreshold { relayTransport?.markNeedsReset() }
    }

    func prepareForNotificationOpen() {
        guard let connection, store?.canContactServer != false else { return }
        if active { syncPriorityGate(); connectionManager.wakeIfBackedOff(); return }
        rt.notificationOpeningUntil = .now.advanced(by: .seconds(5))
        markStaleRelayAfterBackgroundIfNeeded(); syncPriorityGate()
        if connection.network == "tailscale" {
            if tailnet.node != nil { store?.markCurrentSubscriptionStale() }
            tailnet.resumeForForeground(peer: connection.baseURL.host)
        }
    }

    func uploadKeyboardDiagnosticsIfNeeded() {
        guard active, connectionManager.state == .ready, let client = backendDataClient, rt.keyboardDiagUploadTask == nil else { return }
        if let last = rt.lastKeyboardDiagUploadAt, last.duration(to: .now) < .seconds(30) { return }
        let prevSig = rt.lastKeyboardDiagSignature, info = Bundle.main.infoDictionary
        let ver = (info?["CFBundleShortVersionString"] as? String) ?? "", build = (info?["CFBundleVersion"] as? String) ?? ""
        let osVer = UIDevice.current.systemVersion, model = Self.hardwareModelIdentifier()
        rt.keyboardDiagUploadTask = Task.detached(priority: .utility) { [weak self] in
            defer { Task { @MainActor [weak self] in self?.rt.keyboardDiagUploadTask = nil } }
            guard let tail = await KeyboardDiagnosticsLog.readTailOffMain() else { return }
            let sig = "\(tail.byteCount):\(tail.text.suffix(120))"
            guard sig != prevSig else { return }
            if (try? await client.uploadKeyboardDiagnostics(log: tail.text, appVersion: ver, build: build, osVersion: osVer, deviceModel: model)) != nil {
                await MainActor.run { [weak self] in self?.rt.lastKeyboardDiagUploadAt = .now; self?.rt.lastKeyboardDiagSignature = sig }
            }
        }
    }

    private nonisolated static func hardwareModelIdentifier() -> String {
        var sys = utsname(); uname(&sys)
        return withUnsafePointer(to: &sys.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) } }
    }

    func foreground() {
        guard !active else { return }
        active = true; contextDelivery.handOffToForeground(); rt.notificationOpeningUntil = nil
        markStaleRelayAfterBackgroundIfNeeded(); rt.ancillaryStarted = false
        if store?.isObserving == true { store?.markCurrentSubscriptionStale() }
        replyContinuation.foreground(); connectionManager.foreground()
        if let connection, connection.network == "tailscale" {
            tailnet.resumeForForeground(peer: connection.baseURL.host)
        }
        if let store, store.canContactServer {
            store.foreground(); syncPriorityGate(); store.retryPendingNotificationCatchUp(queueIfInFlight: false)
            if store.eventCursor != nil { Task { [weak self] in guard let self, active, self.store === store else { return }; await store.catchUpInbox() } }
        }
        onSummariesChanged?()
    }

    func leavingForeground() {
        let wasOffline = connectionManager.isOffline
        active = false; rt.notificationOpeningUntil = nil; setPriorityGate(false)
        rt.contentRefresh?.cancel(); rt.ancillaryContentRefresh?.cancel(); rt.ancillaryContentRefresh = nil; cancelForegroundContextSync()
        connectionManager.background(); rt.ancillaryStarted = false
        context?.stopPolling(); deviceTelemetry?.background(); health?.background(); sources?.background(); notifications.background()
        lifeIllustrations.stopPolling(); tailnet.diagnostics.flushAsync(); replyContinuation.leavingForeground()
        if lifeIllustrations.settings.enabled || lifeIllustrations.isRefreshing {
            do { try context?.requestIllustrationRefresh() } catch { failure = String(localized: "同步进度暂时无法保存，已有图片仍保留在手机。") }
        }
        if wasOffline {
            rt.relayLeftForegroundAt = nil; relayTransport?.markNeedsReset()
            let pending = store?.hasPendingOutboxDelivery == true || hasPendingAudioUpload?() == true
                || context?.needsDelivery == true || context?.needsIllustrationRefresh == true || interestReading.hasPendingMutations
            if pending { PhoneContextDeliveryScheduler.schedule(pending: true, minimumDelay: 5 * 60) }
            suspendTransportIfIdle()
        } else {
            rt.relayLeftForegroundAt = .now; contextDelivery.request()
        }
    }

    func background() { if connection != nil { PhoneInboxRefresh.schedule() }; replyContinuation.background() }

    func refreshInboxInBackground() async throws -> Bool {
        guard !active else { return false }
        guard let store, store.canContactServer else { throw URLError(.resourceUnavailable) }
        guard !store.isObserving else { return false }
        rt.backgroundInboxReads += 1; defer { rt.backgroundInboxReads -= 1; suspendTransportIfIdle() }
        if connection?.network == "tailscale" { tailnet.resumeForForeground(peer: connection?.baseURL.host) }
        let refreshed = try await store.refreshInboxInBackground()
        if store.hasPendingOutboxDelivery {
            let delivered = (try? await store.deliverPendingInBackground()) ?? false
            return refreshed || delivered
        }
        return refreshed
    }

    private func suspendTransportIfIdle() {
        let opening = rt.notificationOpeningUntil.map { .now < $0 } ?? false
        guard !active, !opening, rt.backgroundInboxReads == 0, !replyContinuation.isActive, !contextDelivery.isActive else { return }
        rt.relayLeftForegroundAt = nil; context?.background(); store?.background()
        if let r = relayTransport { Task { await r.suspend() } }
        lifeIllustrations.cancelSynchronization(); tailnet.suspendSessions()
    }

    func sourcesChanged() {
        guard store?.canContactServer != false, let context else { return }
        do { try context.markSourcesChanged() } catch { failure = String(localized: "同步进度暂时无法保存，录音原文仍保留在手机。"); return }
        if active { if rt.ancillaryStarted { requestForegroundContextSync() } } else { contextDelivery.request() }
    }

    func rememberReadingPosition(_ position: ChatReadingPosition) {
        guard position.isValid, position.sessionID == connection?.assistantID else { return }
        rt.readingPosition = position
        let visible = Set(position.visibleMessageIDs ?? [])
        notifications.rendered(messageIDs: visible, failedRunIDs: Set(visible.filter { $0.hasPrefix("run-status-") }.map { String($0.dropFirst(11)) }))
    }

    func selectSources(_ sources: [SourceReference], title: String, libraryID: UUID? = nil) {
        guard let store, !sources.isEmpty else { return }
        var sessions: [AgentAttachment.RecordingReference.Session] = []
        for (id, refs) in Dictionary(grouping: sources, by: \.sessionID).sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            guard let first = refs.first, refs.allSatisfy({ $0.transcriptVersion == first.transcriptVersion && $0.generation == first.generation }) else {
                recordingReferenceFailure = PhoneContextSync.SyncError.sourceChanged.localizedDescription; return
            }
            sessions.append(.init(sessionID: id, version: first.transcriptVersion, generation: first.generation,
                                  spanIDs: Set(refs.map(\.spanID)).sorted { $0.uuidString < $1.uuidString }))
        }
        let att = AgentAttachment(name: title, kind: .document, mediaType: "application/vnd.momo.recording-reference", byteCount: 0,
                                  recording: .init(libraryID: libraryID ?? archive.libraryInstanceID, sessions: sessions))
        let oldHeader = String(localized: "请根据这些录音稿帮我梳理要做的事：\n")
        let generated = store.draft.hasPrefix(oldHeader) && store.draft.dropFirst(oldHeader.count)
            .split(separator: "\n", omittingEmptySubsequences: false).allSatisfy { URL(string: String($0)).flatMap(RecordingSourceURL.source(for:)) != nil }
        do { try store.setRecordingAttachment(att, replacingDraft: generated ? "" : nil); recordingReferenceFailure = nil }
        catch is AttachmentError { recordingReferenceFailure = String(localized: "无法添加录音引用，请检查附件数量或重新选择较短的录音。") }
        catch { recordingReferenceFailure = error.localizedDescription }
    }

    private func transport(for connection: AgentConnection) throws -> (any AgentTransport)? {
        if connection.network == "relay" {
            guard let code = connection.relayCode else { throw ConnectionError.unsupported }
            return try RelayTransport(endpoint: connection.baseURL, code: code, priorityGate: tailnet.priorityGate)
        }
        guard connection.network == nil || connection.network == "tailscale" else { throw ConnectionError.unsupported }
        return connection.network == "tailscale" ? EmbeddedTailnetTransport(network: tailnet, endpoint: connection.baseURL) : nil
    }

    func dictateAudio(samples: [Float]) async throws -> String {
        guard let client = backendDataClient else { throw ChatVoiceFailure.unavailable }
        guard !samples.isEmpty else { throw ChatVoiceFailure.empty }
        let (bytes, name) = Self.encodeAAC(samples: samples, sampleRate: 16_000).map { ($0, "dictate.m4a") } ?? (Self.encodePCM16WAV(samples: samples, sampleRate: 16_000), "dictate.wav")
        return try await client.dictateAudio(bytes, filename: name).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func encodeAAC(samples: [Float], sampleRate: Double) -> Data? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dictate-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count)),
              let ch = buf.floatChannelData?[0] else { return nil }
        buf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { if let b = $0.baseAddress { ch.update(from: b, count: samples.count) } }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000]
        do {
            do { try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false).write(from: buf) }
            let d = try Data(contentsOf: url); return d.isEmpty ? nil : d
        } catch { return nil }
    }

    private nonisolated static func encodePCM16WAV(samples: [Float], sampleRate: UInt32) -> Data {
        let dataSize = UInt32(samples.count * 2)
        var d = Data(capacity: Int(44 + dataSize))
        func le<T: FixedWidthInteger>(_ v: T) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        d.append(contentsOf: "RIFF".utf8); le(36 + dataSize); d.append(contentsOf: "WAVEfmt ".utf8)
        le(UInt32(16)); le(UInt16(1)); le(UInt16(1)); le(sampleRate); le(sampleRate * 2); le(UInt16(2)); le(UInt16(16))
        d.append(contentsOf: "data".utf8); le(dataSize)
        for s in samples { le(Int16((max(-1.0, min(1.0, s)) * 32767.0).rounded())) }
        return d
    }

    private struct TransportServices {
        let sync: PhoneContextSync, telemetry: PhoneDeviceTelemetrySync?, health: PhoneHealthSync?, sources: PhoneSourcesSync?
        let relay: RelayTransport?, mainEndpoint: RoutedBackendEndpoint, dataEndpoint: RoutedBackendEndpoint?
        let desktop: AgentClient, dataClient: AgentClient?, speechStatus: MacSpeechStatusProbe?
    }

    private func makeTransportServices(_ connection: AgentConnection, key: String, existingStore: RemoteTaskStore? = nil,
                                       reusedTransport: (any AgentTransport)? = nil,
                                       configuration: URLSessionConfiguration = .ephemeral) throws -> (tasks: RemoteTaskStore, services: TransportServices) {
        let explicitTransport = try reusedTransport ?? transport(for: connection)
        let relay = explicitTransport as? RelayTransport
        do {
            let mainEndpoint = try RoutedBackendEndpoint(baseURL: connection.baseURL, transport: explicitTransport)
            let client = try AgentClient(endpoint: mainEndpoint, credential: key, assistantID: connection.assistantID, configuration: configuration)
            let dataEndpoint = try connection.dataURL.map { try RoutedBackendEndpoint(baseURL: $0, transport: explicitTransport) }
            let sharedDataClient = try dataEndpoint.map { try AgentClient(endpoint: $0, credential: key, assistantID: connection.assistantID, configuration: configuration) }
            let tasks: RemoteTaskStore
            if let existingStore { tasks = existingStore }
            else {
                let opened = try Self.openTaskStore(file: directory.appendingPathComponent("tasks.json"), connection: connection, client: client)
                opened.onRunSettled = { [weak self, weak r = interestReading] in r?.markStale(); Task { await self?.context?.refreshMemories() } }
                opened.onUserMessageSent = { ChatHaptics.messageSent() }
                opened.onAssistantReplyStart = { [weak self] in if self?.notifications.chatVisible == true { ChatHaptics.replyStarted() } }
                opened.onAssistantMessage = { [weak self, weak r = interestReading] in r?.markStale(); if self?.notifications.chatVisible == true { ChatHaptics.messageReceived() } }
                opened.onUnreadStateChanged = { [weak self, weak opened] u, synced in guard let self, let opened, self.store === opened else { return }; self.notifications.handleUnreadStateChanged(unread: u, initialSynced: synced) }
                opened.onConnectionDiagnostic = { [weak self, weak opened] op, st, err, retryAt in
                    guard let self, let opened, self.store === opened else { return }
                    self.tailnet.diagnostics.recordChat(op, state: st, error: err, retryAt: retryAt)
                    if st == .retrying, let err { self.connectionManager.requestFailed(err) }
                }
                opened.onAuthenticationRequired = { [weak self, weak opened] in
                    guard let self, let opened, self.store === opened else { return }
                    self.rt.contentRefresh?.cancel(); self.rt.ancillaryContentRefresh?.cancel(); self.rt.ancillaryContentRefresh = nil
                    self.cancelForegroundContextSync(); self.connectionManager.reset(authenticationRequired: true); self.rt.ancillaryStarted = false
                    self.context?.background(); self.deviceTelemetry?.background(); self.health?.background(); self.sources?.background()
                    self.notifications.background(); self.notifications.clearAppBadge(); self.lifeIllustrations.stopPolling(); self.lifeIllustrations.invalidateSupport(); self.interestReading.invalidate(); self.space.invalidate(); self.memoryProjection.reset()
                }
                opened.onConnectionRestored = { [weak self, weak opened] in if let opened { self?.connectionConfirmed(opened) } }
                opened.prepareSubmission = { [weak self] task in if let sync = self?.context { try await sync.prepareSubmission(input: task.input, attachments: task.attachments ?? []) } }
                opened.onResourceInvalidated = { [weak self] in self?.handleResourceInvalidated($0) }
                opened.onSpaceResourceChanged = { [weak self] opID, etag in self?.handleSpaceResourceChanged(originOpID: opID, etag: etag) }
                opened.onNotificationCatchUpLinkFailure = { [weak self, weak opened] err in guard let self, let opened, self.store === opened, self.active else { return }; self.connectionManager.requestFailed(err) }
                opened.onOutboxUploadActivityChanged = { [weak self, weak opened] up in guard let self, let opened, self.store === opened else { return }; self.onOutboxUploadActivityChanged?(up) }
                opened.onForegroundChatSyncChanged = { [weak self, weak opened] pending in guard let self, let opened, self.store === opened else { return }; self.setPriorityGate(self.isForegroundOrOpeningNotification && pending) }
                tasks = opened
            }
            interestReading.configure(client: client, scope: connection.workspaceID.uuidString)
            space.configure(client: client, scope: connection.workspaceID.uuidString)
            let sync = try PhoneContextSync(directory: directory, archive: archive, deviceID: deviceID, connection: connection, key: key, configuration: configuration, transport: explicitTransport, sharedClient: sharedDataClient, deferHeavyDiskLoad: true)
            sync.configurationFingerprint = transcriptionFingerprint
            let telemetry = try? PhoneDeviceTelemetrySync(directory: directory, deviceID: deviceID, connection: connection, key: key, transport: explicitTransport, expectedLibraryID: archive.libraryInstanceID, initialWatchStatus: rt.latestWatchStatus, watchPeerStateProvider: { [weak self] in self?.watchPeerStateLabel?() }, sharedClient: sharedDataClient)
            let health = try? PhoneHealthSync(directory: directory, deviceID: deviceID, connection: connection, key: key, transport: explicitTransport, sharedClient: sharedDataClient)
            let sources: PhoneSourcesSync?
            do {
                sources = try PhoneSourcesSync(directory: directory, deviceID: deviceID, connection: connection, key: key, transport: explicitTransport, reader: PhoneSourcesReader(directory: directory), sharedClient: sharedDataClient)
                if sourcesFailure != nil { sourcesFailure = nil }
            } catch { sources = nil; sourcesFailure = String(localized: "资料来源暂时无法读取，请解锁后重新打开 App。") }

            let onAuth: @MainActor (Error) -> Void = { [weak tasks] err in tasks?.recordConnectionFailure(err) }
            let onLink: @MainActor (Error) -> Void = { [weak self, weak tasks] err in guard let self, let tasks, self.store === tasks else { return }; self.connectionManager.requestFailed(err) }
            sync.onConnectionConfirmed = { [weak self, weak tasks] in if let tasks { self?.connectionConfirmed(tasks) } }
            sync.onAuthenticationRequired = onAuth; sync.onLinkFailure = onLink
            sync.recordingSummaries?.onAuthenticationRequired = onAuth; sync.recordingSummaries?.onLinkFailure = onLink
            sync.recordingSummaries?.onChanged = { [weak self] in self?.onSummariesChanged?() }
            sync.recordingSummaries?.shouldDeferBulkBackfill = { [weak self] in self?.shouldDeferBulkBackgroundSync?() == true }
            telemetry?.onAuthenticationRequired = onAuth; telemetry?.onLinkFailure = onLink
            health?.onAuthenticationRequired = onAuth; health?.onLinkFailure = onLink
            health?.onDisabled = { [weak self] in self?.onHealthDisabled?() }
            sources?.onAuthenticationRequired = onAuth; sources?.onLinkFailure = onLink
            lifeIllustrations.onAuthenticationRequired = onAuth; lifeIllustrations.onLinkFailure = onLink
            interestReading.onAuthenticationRequired = onAuth; interestReading.onLinkFailure = onLink

            let speechStatus: MacSpeechStatusProbe? = sharedDataClient.map { dataClient in
                lifeIllustrations.configure(client: dataClient, scope: connection.workspaceID.uuidString)
                return MacSpeechStatusProbe(client: dataClient) { [weak self, weak tasks] err in
                    guard let self, let tasks, self.store === tasks else { return }
                    if let err { if case AgentClientError.http(401, _, _, _) = err { tasks.recordConnectionFailure(err) } else { self.connectionManager.requestFailed(err) } }
                    else { self.connectionConfirmed(tasks) }
                }
            }
            return (tasks, TransportServices(sync: sync, telemetry: telemetry, health: health, sources: sources, relay: relay, mainEndpoint: mainEndpoint, dataEndpoint: dataEndpoint, desktop: client, dataClient: sharedDataClient, speechStatus: speechStatus))
        } catch {
            if let relay { Task { await relay.suspend() } }
            throw error
        }
    }

    private static func openTaskStore(file: URL, connection: AgentConnection, client: AgentClient) throws -> RemoteTaskStore {
        do { return try RemoteTaskStore(file: file, connection: connection, client: client) }
        catch {
            struct Header: Decodable { let connection: AgentConnection }
            if let raw = try? Data(contentsOf: file), let h = try? JSONDecoder().decode(Header.self, from: raw), !h.connection.hasSameIdentity(as: connection) { throw error }
            let backup = file.deletingLastPathComponent().appendingPathComponent(file.deletingPathExtension().lastPathComponent + ".corrupted.json")
            try? FileManager.default.removeItem(at: backup); try? FileManager.default.moveItem(at: file, to: backup)
            return try RemoteTaskStore(file: file, connection: connection, client: client)
        }
    }

    private static func query(_ id: UUID, service: String = "MoMoAgent.MacConnection") -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: id.uuidString]
    }
    private static func readKey(_ id: UUID) throws -> String {
        for svc in ["MoMoAgent.MacConnection", "WatchMyLife.MacConnection"] {
            var q = query(id, service: svc); q[kSecReturnData as String] = true; var res: CFTypeRef?
            if SecItemCopyMatching(q as CFDictionary, &res) == errSecSuccess, let d = res as? Data, let k = String(data: d, encoding: .utf8) {
                if svc != "MoMoAgent.MacConnection" { try? writeKey(k, id: id) }
                return k
            }
        }
        throw ConnectionError.credentialUnavailable
    }
    private static func writeKey(_ key: String, id: UUID) throws {
        let q = query(id), val = Data(key.utf8)
        let st = SecItemUpdate(q as CFDictionary, [kSecValueData as String: val] as CFDictionary)
        if st == errSecItemNotFound {
            var item = q; item[kSecValueData as String] = val; item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw ConnectionError.credentialUnavailable }
        } else if st != errSecSuccess { throw ConnectionError.credentialUnavailable }
    }
    private static func deleteKey(id: UUID) { SecItemDelete(query(id) as CFDictionary) }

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

@Observable @MainActor
final class MacSpeechStatusProbe {
    enum State: Equatable { case checking, connected(MacTranscriptionStatus), failed(String) }
    let client: AgentClient
    private(set) var state = State.checking
    private(set) var lastResponseAt: Date?
    @ObservationIgnored private var freshUntil: ContinuousClock.Instant?
    @ObservationIgnored private var pending: Task<MacTranscriptionStatus, Error>?
    private let onResult: (Error?) -> Void

    init(client: AgentClient, onResult: @escaping (Error?) -> Void = { _ in }) { self.client = client; self.onResult = onResult }

    func refresh(force: Bool = false) async throws -> MacTranscriptionStatus {
        try Task.checkCancellation()
        if let pending { return try await pending.value }
        if !force, let freshUntil, .now < freshUntil, case .connected(let value) = state { return value }
        if case .failed = state { state = .checking }
        let req = Task {
            do {
                let resp = try await client.transcriptionStatus(); try Task.checkCancellation()
                lastResponseAt = Date(); freshUntil = .now.advanced(by: .seconds(5)); state = .connected(resp); pending = nil; onResult(nil)
                return resp
            } catch {
                try Task.checkCancellation(); pending = nil
                if (error as? URLError)?.code == .timedOut { state = .failed(String(localized: "连接超时，请重试。")) }
                else if AgentTransportFailure.isSocketOrLinkFailure(error) { state = .failed(String(localized: "无法连接服务。请检查网络或代理后重试。")) }
                else { state = .failed(error.localizedDescription) }
                onResult(error); throw error
            }
        }
        pending = req; return try await req.value
    }

    func updateSettings(_ settings: MacSpeechSettings) async throws -> MacSpeechSettings {
        let saved = try await client.updateSpeechSettings(settings)
        onResult(nil); pending?.cancel(); pending = nil; freshUntil = nil
        if case .connected(var resp) = state { resp.settings = saved; state = .connected(resp) }
        return saved
    }
}

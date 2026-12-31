import Foundation
import Observation
import OSLog
import UIKit
import MoMoAgentClient
import MoMoArchive
import MoMoLink

/// iPhone application runtime in Mac-as-Backend architecture.
///
/// iPhone runs zero local speech models. Watch and Bluetooth Earphone audio chunks arrive into
/// `ArchiveStore` and are silently relayed to Mac via `AudioUploadCoordinator`, which also pulls
/// Mac-authoritative MOSS Core ML + ReDimNet2+ transcripts back into local SQLite for offline reading.
@MainActor @Observable
final class PhoneRuntime {
    let archive: ArchiveStore
    let remoteAgent: PhoneRemoteAgent
    let uploader: AudioUploadCoordinator
    var lifeIllustrations: LifeIllustrationStore { remoteAgent.lifeIllustrations }
    let playback: AudioPlaybackController
    let speechSettings: PhoneSpeechSettings
    let library: LibraryModel
    let dayContext: TimelineDayContextStore
    let earphone: EarphoneCaptureRuntime?
    let updater: PhoneUpdater
    private(set) var failure: String?
    private(set) var statusFailure: String?
    private(set) var syncFailure: String?
    private(set) var refreshFailure: String?
    private(set) var audioMaintenanceFailure: String?
    private(set) var ready = false

    @ObservationIgnored private let receiver: PhoneReceiveCoordinator
    @ObservationIgnored private let transport: WatchConnectivityTransport?
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var refreshRequested = false
    @ObservationIgnored private var fileReconciliationRequested = false
    @ObservationIgnored private var lastFullFileReconciliationAt: Date?
    @ObservationIgnored private var lastDocumentProjectionUptime: Double = -.infinity
    @ObservationIgnored private var deferredProjectionTask: Task<Void, Never>?
    @ObservationIgnored private var starting = false
    @ObservationIgnored private var startWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var foregrounding = false
    @ObservationIgnored private var foregroundWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var transportActivated = false
    @ObservationIgnored private var fileProtectionRepaired = false
    @ObservationIgnored private var isForeground = false
    @ObservationIgnored private let playbackEarphoneLeaseBridge = PlaybackEarphoneLeaseBridge()
    @ObservationIgnored private var lastAudioMaintenance: Date?
    @ObservationIgnored private var audioMaintenance: Task<Void, Never>?
    @ObservationIgnored private var audioMaintenanceFollowUp: Task<Void, Never>?
    @ObservationIgnored private var audioMaintenanceRequested = false
    @ObservationIgnored private var obsoleteArtifactsRemoved = false
    @ObservationIgnored private var libraryPresentationDeferred = false
    @ObservationIgnored private var isChatTabActive = false
    @ObservationIgnored private var pendingSummariesRefresh = false
    @ObservationIgnored private var pendingRemoteSummaryLookup = false
    @ObservationIgnored private var deferredLibraryTask: Task<Void, Never>?
    @ObservationIgnored private var deferredLibraryCompletionTask: Task<Void, Never>?
    @ObservationIgnored private var deferredUpdateCheckTask: Task<Void, Never>?
    @ObservationIgnored private let logger = Logger(subsystem: "com.momoagent.ios", category: "LibraryRefresh")
#if DEBUG
    @ObservationIgnored var uiTestConfiguration: PhoneUITestConfiguration?
#endif

    init(
        archive: ArchiveStore,
        remoteAgent: PhoneRemoteAgent,
        playback: AudioPlaybackController,
        receiver: PhoneReceiveCoordinator,
        transport: WatchConnectivityTransport?,
        deviceID: UUID = UUID(),
        earphone: EarphoneCaptureRuntime? = nil,
        updater: PhoneUpdater = PhoneUpdater()
    ) throws {
        self.archive = archive
        self.earphone = earphone
        self.updater = updater
        self.remoteAgent = remoteAgent
        self.playback = playback
        self.receiver = receiver
        self.transport = transport
        speechSettings = PhoneSpeechSettings()
        library = LibraryModel(
            archive: archive,
            configurationFingerprint: nil,
            cachedSummaries: { [weak remoteAgent] revisions in
                remoteAgent?.cachedRecordingSummaries(revisions) ?? [:]
            },
            cachedSummariesByFingerprint: { [weak remoteAgent] fingerprints in
                remoteAgent?.cachedRecordingSummariesByFingerprint(fingerprints) ?? [:]
            },
            cachedSummaryForWindow: { [weak remoteAgent] window, revision, fingerprint in
                remoteAgent?.cachedRecordingSummary(for: window, revision: revision, fingerprint: fingerprint)
            },
            summarize: { [weak remoteAgent] windows in
                try await remoteAgent?.summarizeRecordings(windows) ?? [:]
            }
        )
        dayContext = TimelineDayContextStore(
            rootURL: archive.rootURL,
            deviceID: deviceID,
            healthProvider: { [weak remoteAgent] in remoteAgent?.health },
            sourcesProvider: { [weak remoteAgent] in remoteAgent?.sources },
            illustrationsProvider: { [weak remoteAgent] in remoteAgent?.lifeIllustrations },
            clientProvider: { [weak remoteAgent] in
                guard let remoteAgent, remoteAgent.store?.canContactServer != false else { return nil }
                return remoteAgent.backendDataClient
            }
        )
        var refreshCallback: (@MainActor () async -> Void)?
        uploader = AudioUploadCoordinator(
            archive: archive,
            deviceID: deviceID,
            speechStatusProvider: { [weak remoteAgent] in
                guard let remoteAgent, remoteAgent.store?.canContactServer != false else { return nil }
                let permitsForeground = remoteAgent.connectionManager.permitsForegroundTransfers
                let permitsBackground = remoteAgent.contextDelivery.isActive && remoteAgent.connectionManager.permitsBackgroundDelivery
                guard permitsForeground || permitsBackground else { return nil }
                return remoteAgent.speechStatus
            },
            onTranscriptsUpdated: {
                await refreshCallback?()
            },
            onLinkFailure: { [weak remoteAgent] error in
                remoteAgent?.connectionManager.requestFailed(error)
            },
            onAuthenticationRequired: { [weak remoteAgent] error in
                remoteAgent?.store?.recordConnectionFailure(error)
            },
            shouldYieldForPriorityTransfer: { [weak remoteAgent] in
                remoteAgent?.store?.hasActiveOutboxUpload == true
                    || (remoteAgent?.active == true && remoteAgent?.store?.hasPendingForegroundChatSync == true)
            }
        )
        refreshCallback = { [weak self] in
            guard let self else { return }
            Task { [weak remoteAgent = self.remoteAgent] in
                await remoteAgent?.context?.recordingSummaries?.syncCompletedSummaries(minimumInterval: 15)
            }
            if !self.libraryPresentationDeferred {
                await self.refresh(reconcileFiles: false)
            }
        }
        remoteAgent.hasPendingAudioUpload = { [weak uploader] in
            uploader?.hasPendingWork == true
        }
        remoteAgent.shouldDeferBulkBackgroundSync = { [weak uploader] in
            uploader?.shouldDeferBulkBackgroundSync == true
        }
        remoteAgent.onAudioRelayCycle = { [weak uploader] deadline in
            try await uploader?.deliverInBackgroundPass(deadline: deadline)
        }
        remoteAgent.onAudioRelayCancel = { [weak uploader] in
            uploader?.cancelActiveNetworkWork()
        }
        remoteAgent.onConnectionConfirmed = { [weak uploader, weak dayContext] in
            uploader?.handleNetworkPathRecovered()
            dayContext?.flushPendingSyncToMac()
        }
        remoteAgent.onOutboxUploadActivityChanged = { [weak self] uploadActive in
            guard let self, !uploadActive, self.isForeground, self.uploader.hasPendingWork else { return }
            self.uploader.requestUpload()
        }
        remoteAgent.onHealthDisabled = { [weak dayContext] in
            dayContext?.handleHealthDisabled()
        }
        remoteAgent.onRemoteTranscriptsInvalidated = { [weak uploader] in
            Task { await uploader?.syncRemoteTranscriptsFromMac() }
        }
        playback.remoteClientProvider = { [weak remoteAgent] in
            guard let remoteAgent, remoteAgent.store?.canContactServer != false else { return nil }
            return remoteAgent.backendDataClient
        }
        playback.onRemoteLinkFailure = { [weak remoteAgent] error in
            remoteAgent?.connectionManager.requestFailed(error)
        }

        speechSettings.onDayStartHourChanged = { [weak self] in
            guard let self else { return }
            self.library.timeline.handleDayBoundaryChanged()
            Task { await self.library.refresh() }
        }
        library.timeline.summaryWaitingMessage = { [weak remoteAgent] revision in
            remoteAgent?.context?.recordingSummaries?.waitingMessage(for: revision)
        }
        library.timeline.isSummaryPending = { [weak remoteAgent] revision in
            remoteAgent?.context?.recordingSummaries?.isPending(for: revision) ?? false
        }
        library.timeline.loadCompletedSummaries = { [weak remoteAgent] windows in
            try await remoteAgent?.context?.recordingSummaries?.loadCompletedSummaries(for: windows)
        }
        library.timeline.prefetchCompletedSummaries = { [weak remoteAgent] windows in
            try await remoteAgent?.context?.recordingSummaries?.loadCompletedSummaries(for: windows, prefetch: true)
        }
        remoteAgent.onSummariesChanged = { [weak self] in
            guard let self else { return }
            if self.isChatTabActive {
                self.pendingSummariesRefresh = true
                return
            }
            self.library.timeline.refreshCachedSummaries()
        }
        remoteAgent.onRemoteSummariesInvalidated = { [weak self] in
            guard let self else { return }
            if self.isChatTabActive {
                self.pendingRemoteSummaryLookup = true
                return
            }
            self.library.timeline.refreshSummariesFromRemote()
        }

        receiver.onChanged = { [weak self] in await self?.archiveChanged() }
        receiver.onFailure = { [weak self] message in self?.setFailure(message) }
        receiver.onSyncFailure = { [weak self] message in self?.setSyncFailure(message) }
        receiver.onAudioReceived = { [weak self] chunkID in self?.audioReceived(chunkID) }

        if let earphone {
            playbackEarphoneLeaseBridge.bind(playback: playback, earphone: earphone)
        }
        // Phone-side capture (iPhone built-in mic or Bluetooth earphone) is archived in-process
        // and follows the same Mac upload path as Watch audio.
        earphone?.onDelivered = { [weak self] chunkIDs in
            guard let self else { return }
            for chunkID in chunkIDs { self.audioReceived(chunkID) }
            await self.archiveChanged()
        }
        earphone?.onPublishCaptureLease = { [weak receiver] lease, awaitPeerReply in
            guard let receiver else { return nil }
            return await receiver.publishCaptureLease(lease, awaitPeerReply: awaitPeerReply)
        }
        earphone?.currentWatchObservation = { [weak receiver] in
            receiver?.currentWatchStatus
        }
        receiver.currentCaptureLease = { [weak earphone] in
            earphone?.settings.captureLease ?? .initial
        }
        receiver.onStatusFailure = { [weak self] message in self?.setStatusFailure(message) }
        receiver.onStatusChanged = { [weak self] in
            guard let self, !self.libraryPresentationDeferred else { return }
            await self.library.refresh(inspectFiles: false)
        }
        receiver.onCurrentWatchStatusChanged = { [weak self] observation in
            guard let self else { return }
            self.library.updateCurrentWatchStatus(observation)
            self.remoteAgent.updateWatchStatus(observation)
            self.earphone?.handleWatchStatusObservation(observation)
        }
        remoteAgent.watchPeerStateLabel = { [weak receiver] in
            switch receiver?.peerState ?? .notPaired {
            case .available: "available"
            case .notPaired: "not_paired"
            case .companionNotInstalled: "companion_not_installed"
            }
        }
        library.timeline.preparePlayback = { [weak self] windows in
            guard let self else { return }
            let targets = windows.filter { !$0.sources.isEmpty }.map { AudioPlaybackTarget.window($0.id, $0.sources) }
            self.playback.requestWaveformPreparation(for: targets, run: self.isForeground && !self.isChatTabActive)
        }
    }

    func setActiveTabIsChat(_ active: Bool) {
        isChatTabActive = active
        if active {
            playback.suspendWaveformPreparation()
        } else {
            flushPendingSummariesIfNeeded()
            if isForeground {
                if libraryPresentationDeferred {
                    deferredLibraryTask?.cancel()
                    deferredLibraryTask = nil
                    _ = startOrJoinDeferredForegroundLibraryWork()
                } else {
                    playback.requestWaveformPreparation()
                }
            }
        }
    }

    func activateTransportIfNeeded() {
        guard !transportActivated, let transport else { return }
        transportActivated = true
        transport.activate()
    }

    private func archiveChanged() async {
        if isForeground {
            uploader.requestUpload()
        } else {
            remoteAgent.contextDelivery.request()
        }
        if !libraryPresentationDeferred {
            await refresh(reconcileFiles: false, deferBurstProjection: true)
        }
    }

    private func audioReceived(_ chunkID: UUID) {
        uploader.notePendingUploadArrived()
        if isForeground {
            uploader.requestUpload()
        } else {
            // Single background grant owner: PhoneContextDelivery drives AudioUploadCoordinator.deliverInBackgroundPass().
            remoteAgent.contextDelivery.request()
        }
        playback.requestWaveformPreparation(chunkID: chunkID, run: isForeground && !isChatTabActive)
    }

    func start(backgroundOnly: Bool = false) async {
        guard !ready else { return }
        if starting {
            await withCheckedContinuation { startWaiters.append($0) }
            return
        }
        starting = true
        defer {
            starting = false
            let waiters = startWaiters
            startWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        do {
#if DEBUG
            if let test = uiTestConfiguration {
                try await test.stageTimeline(in: archive, fingerprint: nil)
#if targetEnvironment(simulator)
                try await test.connectRemoteFixture(remoteAgent)
                try await test.configureLifeIllustrations(lifeIllustrations)
#endif
                try await test.stageWatchStatus(in: archive, receiver: receiver)
                if test.showStatusFailure { statusFailure = String(localized: "手表状态暂时无法更新，请稍后重试。") }
                uiTestConfiguration = nil
            }
#endif
            let coldStartStartedMs = APIPerformanceMonitor.uptimeMilliseconds()
            try await archive.recoverInterruptedJobs()
            try await archive.recoverPendingExpirations()
            let deferForChat = !backgroundOnly && isForeground && isChatTabActive
            if (backgroundOnly && !isForeground) || deferForChat {
                libraryPresentationDeferred = true
            } else {
                try await prepareLibraryPresentation(coldStartStartedMs: coldStartStartedMs)
            }
            ready = true
            if isForeground, !deferForChat { playback.requestWaveformPreparation() }
            activateTransportIfNeeded()
            if !deferForChat {
                await receiver.reconcile()
                remoteAgent.updateWatchStatus(receiver.currentWatchStatus)
                remoteAgent.sourcesChanged()
                await uploader.refreshCounts()
                if isForeground {
                    uploader.foreground()
                } else if uploader.hasPendingWork {
                    remoteAgent.contextDelivery.request()
                }
            }
        } catch { failure = String(localized: "本机资料恢复未完成：\(error.localizedDescription)") }
    }

    private func prepareLibraryPresentation(coldStartStartedMs: Double? = nil) async throws {
        try await archive.discardPunctuationOnlyTranscripts()
        try await archive.upgradeSpeakerProfilesIfNeeded()
        await library.refresh(inspectFiles: false)
        if let coldStartStartedMs {
            archive.performanceMonitor.record(
                .coldStartToTimelineInteractive,
                durationMs: APIPerformanceMonitor.uptimeMilliseconds() - coldStartStartedMs,
                itemCount: library.recordings.count
            )
        }
        do { try await archive.removeAbandonedExports() }
        catch { failure = String(localized: "上次导出的临时文件尚未清理：\(error.localizedDescription)") }
        do { try await archive.cleanDeletedFiles() }
        catch { failure = String(localized: "部分已删除资料的文件尚未清理：\(error.localizedDescription)") }
        // Only reconcile blocked/changed sessions on cold start so launch never full-scans
        // every historical recording directory before the app becomes interactive.
        await refresh(reconcileFiles: false)
    }

    private func setFailure(_ value: String?) {
        if failure != value { failure = value }
    }

    private func setStatusFailure(_ value: String?) {
        if statusFailure != value { statusFailure = value }
    }

    private func setSyncFailure(_ value: String?) {
        if syncFailure != value { syncFailure = value }
    }

    private func setRefreshFailure(_ value: String?) {
        if refreshFailure != value { refreshFailure = value }
    }

    func dismissFailure() {
        setFailure(nil)
        setStatusFailure(nil)
        setSyncFailure(nil)
        setRefreshFailure(nil)
        if audioMaintenanceFailure != nil { audioMaintenanceFailure = nil }
        library.dismissSpeakerFeedbackFailure()
        receiver.dismissFailures()
    }

    func foreground() async {
        isForeground = true
        remoteAgent.foreground()
        if foregrounding {
            await withCheckedContinuation { foregroundWaiters.append($0) }
            return
        }
        foregrounding = true
        defer {
            foregrounding = false
            let waiters = foregroundWaiters
            foregroundWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        guard isForeground else { return }
        if !fileProtectionRepaired {
            fileProtectionRepaired = true
            let archive = self.archive
            Task.detached(priority: .utility) { await archive.repairFileProtectionIfNeeded() }
        }
        let startedCold = !ready
        if startedCold {
            await start()
        }
        guard ready, isForeground else { return }
        scheduleDeferredUpdateCheck()
        // Wait briefly for WCSession activation + restored Watch applicationContext before auto-starting
        // iPhone capture on cold launch so a newer Watch lease preempts the mic cleanly.
        if earphone?.settings.device.capturesOnPhone == true, earphone?.isActive == false {
            await receiver.waitForInitialWatchContext(timeout: .milliseconds(500))
        }
        guard ready, isForeground else { return }
        // iOS only lets capture start in the foreground.
        await earphone?.foreground()
        receiver.ensureLocalSyncListening()
        transport?.allowControlReplay()
        requestWatchStatus(viewing: false)
        if isChatTabActive, libraryPresentationDeferred {
            // Rebind and push fresh LocalSync endpoint immediately regardless of active tab.
            Task { @MainActor [weak self] in
                await self?.receiver.publishStatus(refreshObservation: true)
            }
            scheduleDeferredForegroundLibraryWork()
            return
        }
        await receiver.reconcile()
        remoteAgent.updateWatchStatus(receiver.currentWatchStatus)
        uploader.foreground()
        if libraryPresentationDeferred {
            do { try await prepareLibraryPresentation() }
            catch { refreshFailure = String(localized: "资料界面尚未更新：\(error.localizedDescription)"); return }
            guard isForeground else { return }
            libraryPresentationDeferred = false
        } else if !startedCold {
            let needsFullFileCheck = lastFullFileReconciliationAt.map { Date().timeIntervalSince($0) >= 300 } ?? true
            await refresh(reconcileFiles: needsFullFileCheck)
            guard isForeground else { return }
        }
        if !isChatTabActive {
            playback.requestWaveformPreparation()
        }
    }

    private func scheduleDeferredUpdateCheck() {
        guard updater.automaticChecksEnabled else { return }
        deferredUpdateCheckTask?.cancel()
        deferredUpdateCheckTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
            guard let self, !Task.isCancelled, self.isForeground else { return }
            self.deferredUpdateCheckTask = nil
            self.updater.checkOnForegroundIfNeeded()
        }
    }

    private func scheduleDeferredForegroundLibraryWork() {
        guard deferredLibraryCompletionTask == nil else { return }
        deferredLibraryTask?.cancel()
        deferredLibraryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard let self, !Task.isCancelled, self.isForeground else { return }
            self.deferredLibraryTask = nil
            await self.startOrJoinDeferredForegroundLibraryWork().value
        }
    }

    @discardableResult
    private func startOrJoinDeferredForegroundLibraryWork() -> Task<Void, Never> {
        if let existing = deferredLibraryCompletionTask {
            return existing
        }
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            defer { self.deferredLibraryCompletionTask = nil }
            await self.completeDeferredForegroundLibraryWork()
        }
        deferredLibraryCompletionTask = task
        return task
    }

    private func completeDeferredForegroundLibraryWork() async {
        guard ready, isForeground else { return }
        let wasDeferred = libraryPresentationDeferred
        await receiver.reconcile()
        remoteAgent.updateWatchStatus(receiver.currentWatchStatus)
        await uploader.refreshCounts()
        guard isForeground else { return }
        uploader.foreground()
        guard !isChatTabActive else {
            // Keep Transcripts SQLite projection (`discardPunctuationOnlyTranscripts`) and
            // background waveform AudioConverter XPC decoding paused while the user is on Chat.
            return
        }
        if wasDeferred, libraryPresentationDeferred {
            do { try await prepareLibraryPresentation() }
            catch {
                refreshFailure = String(localized: "资料界面尚未更新：\(error.localizedDescription)")
                return
            }
            guard isForeground else { return }
            libraryPresentationDeferred = false
        }
        if !isChatTabActive {
            playback.requestWaveformPreparation()
        }
    }

    func requestWatchStatus(viewing requestedViewing: Bool = false) {
        transport?.requestPeerStatus(viewing: requestedViewing && isForeground, passive: false)
    }

    /// Runs synchronously on scene deactivation, before iOS can suspend the process.
    func leavingForeground() {
        guard isForeground else { return }
        isForeground = false
        deferredLibraryTask?.cancel()
        deferredLibraryTask = nil
        deferredLibraryCompletionTask?.cancel()
        deferredLibraryCompletionTask = nil
        deferredUpdateCheckTask?.cancel()
        deferredUpdateCheckTask = nil
        audioMaintenanceFollowUp?.cancel()
        audioMaintenanceFollowUp = nil
        uploader.background()
        remoteAgent.leavingForeground()
        if earphone?.isActive == true, earphone?.isAudioSessionYielded == true {
            // Hand audio session back to continuous capture while still leaving foreground
            // so reclaiming the microphone does not hit background inactive-session restrictions.
            Task { @MainActor [weak self] in
                guard let self, !self.isForeground else { return }
                await self.playback.stop(deactivateImmediately: true)
            }
        }
    }

    func background() async {
        guard !isForeground else { return }
        deferredLibraryTask?.cancel()
        deferredLibraryTask = nil
        deferredLibraryCompletionTask?.cancel()
        deferredLibraryCompletionTask = nil
        deferredUpdateCheckTask?.cancel()
        deferredUpdateCheckTask = nil
        libraryPresentationDeferred = true
        uploader.background()
        remoteAgent.background()
        playback.suspendWaveformPreparation()
        guard !isForeground else { return }
        await playback.stop(deactivateImmediately: true)
        try? archive.performanceMonitor.flushNow()
    }

    func didMutateSpeakers() async {
        // Mac's VoiceprintStore increments `revision` & `updated` on every modified source;
        // incremental sync pulls only changed recordings without wiping historical cache.
        await uploader.syncRemoteTranscriptsFromMac(force: false, maxWait: .seconds(6))
        await library.refresh()
        remoteAgent.sourcesChanged()
    }

    func didCommitTargetedSpeakerFeedback() async {
        await uploader.syncRemoteTranscriptsFromMac(force: false, maxWait: .seconds(6))
        await library.refresh()
        remoteAgent.sourcesChanged()
    }

    func prepareSourcesForDiscussion(_ sources: [SourceReference]) async -> [SourceReference] {
        await library.awaitPendingSpeakerFeedback()
        guard !sources.isEmpty else { return [] }
        return (try? await archive.resolveCurrentSpeakerSources(sources)) ?? sources
    }

    func discussionLibraryID(for sources: [SourceReference]) async -> UUID {
        let sessionIDs = Set(sources.map(\.sessionID))
        guard !sessionIDs.isEmpty else { return archive.libraryInstanceID }
        var resolvedLibraries = Set<UUID>()
        for sessionID in sessionIDs {
            if let remoteLib = try? await archive.remoteSourceLibraryID(forSession: sessionID) {
                resolvedLibraries.insert(remoteLib)
            } else {
                resolvedLibraries.insert(archive.libraryInstanceID)
            }
        }
        return resolvedLibraries.count == 1 ? (resolvedLibraries.first ?? archive.libraryInstanceID) : archive.libraryInstanceID
    }

    private func flushPendingSummariesIfNeeded() {
        if pendingSummariesRefresh {
            pendingSummariesRefresh = false
            library.timeline.refreshCachedSummaries()
        }
        if pendingRemoteSummaryLookup {
            pendingRemoteSummaryLookup = false
            library.timeline.refreshSummariesFromRemote()
        }
    }

    func refreshLibraryOnAppear() async {
        // Render local SQLite timeline immediately; never block Transcripts tab appearance
        // behind a multi-second DERP sync. Remote transcript arrival triggers `onTranscriptsUpdated`.
        await library.timeline.refresh()
        if libraryPresentationDeferred || deferredLibraryCompletionTask != nil {
            deferredLibraryTask?.cancel()
            deferredLibraryTask = nil
            await startOrJoinDeferredForegroundLibraryWork().value
        } else if !library.hasLoadedOnce {
            await library.refresh(inspectFiles: false)
        }
        if remoteAgent.connectionManager.permitsForegroundTransfers {
            lifeIllustrations.requestRefresh(minimumInterval: 30)
            Task { @MainActor [weak self] in
                guard let self, self.remoteAgent.connectionManager.permitsForegroundTransfers else { return }
                await self.uploader.syncRemoteTranscriptsFromMac(maxWait: .seconds(6))
                self.uploader.requestUpload()
            }
        }
        if let last = lastFullFileReconciliationAt, Date().timeIntervalSince(last) < 30 {
            return
        }
        await refresh(reconcileFiles: false)
    }

    func refresh(reconcileFiles: Bool = true, awaitRemoteSync: Bool = false, deferBurstProjection: Bool = false) async {
        if reconcileFiles {
            remoteAgent.sourcesChanged()
            if awaitRemoteSync {
                lifeIllustrations.requestRefresh()
                async let summarySync: Void = remoteAgent.context?.recordingSummaries?.syncCompletedSummaries(minimumInterval: 0) ?? ()
                await uploader.syncRemoteTranscriptsFromMac(maxWait: .seconds(8))
                await summarySync
                uploader.requestUpload()
            } else {
                if remoteAgent.connectionManager.permitsForegroundTransfers {
                    lifeIllustrations.requestRefresh(minimumInterval: 30)
                    Task { @MainActor [weak self] in
                        guard let self, self.remoteAgent.connectionManager.permitsForegroundTransfers else { return }
                        await self.uploader.syncRemoteTranscriptsFromMac(maxWait: .seconds(8))
                        await self.remoteAgent.context?.recordingSummaries?.syncCompletedSummaries(minimumInterval: 15)
                        self.uploader.requestUpload()
                    }
                }
            }
        }
        let nowUptime = Double(DispatchTime.now().uptimeNanoseconds) * 1e-9
        if deferBurstProjection, !reconcileFiles, nowUptime - lastDocumentProjectionUptime < 10.0 {
            await library.refresh(inspectFiles: false)
            scheduleDeferredDocumentProjection()
            return
        }
        deferredProjectionTask?.cancel()
        deferredProjectionTask = nil
        refreshRequested = true
        fileReconciliationRequested = fileReconciliationRequested || reconcileFiles
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        while refreshRequested, !Task.isCancelled {
            refreshRequested = false
            let reconcileFiles = fileReconciliationRequested
            fileReconciliationRequested = false
            var stage = String(localized: "核对录音文件")
            do {
                _ = try await archive.reconcileDocumentFiles(onlyBlockedOrChanged: !reconcileFiles)
                if reconcileFiles { lastFullFileReconciliationAt = Date() }
                stage = String(localized: "保存转录文件")
                try await archive.projectPendingDocuments(includeUnchanged: false)
                lastDocumentProjectionUptime = Double(DispatchTime.now().uptimeNanoseconds) * 1e-9
                stage = String(localized: "更新资料引用")
                try await invalidatePendingContexts()
                setRefreshFailure(nil)
            } catch is CancellationError { return }
            catch {
                let native = error as NSError
                logger.error("Library refresh failed at \(stage, privacy: .public): \(native.domain, privacy: .public) / \(native.code)")
                setRefreshFailure(String(localized: "\(stage)未完成：\(error.localizedDescription)"))
            }
            await library.refresh(inspectFiles: reconcileFiles)
            requestAudioMaintenance()
        }
    }

    private func scheduleDeferredDocumentProjection() {
        guard deferredProjectionTask == nil else { return }
        deferredProjectionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, let self else { return }
            self.deferredProjectionTask = nil
            guard !self.libraryPresentationDeferred else { return }
            await self.refresh(reconcileFiles: false, deferBurstProjection: false)
        }
    }

    func requestAudioMaintenance(force: Bool = false) {
        if force { audioMaintenanceRequested = true }
        guard audioMaintenance == nil,
              force || Date().timeIntervalSince(lastAudioMaintenance ?? .distantPast) >= 60 else { return }
        audioMaintenanceRequested = true
        audioMaintenance = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer { self.audioMaintenance = nil }
            repeat {
                self.audioMaintenanceRequested = false
                do {
                    if !self.obsoleteArtifactsRemoved {
                        do {
                            try await self.archive.removeObsoleteArtifacts()
                            self.obsoleteArtifactsRemoved = true
                        } catch is CancellationError { return }
                        catch { self.audioMaintenanceFailure = String(localized: "旧缓存清理未完成：\(error.localizedDescription)") }
                    }
                    try await self.archive.recoverPendingExpirations()
                    var changed = false
                    while !Task.isCancelled {
                        // Retention automatically protects unuploaded chunks via mac_audio_uploads.
                        let removed = try await self.archive.applyRetention(replayFloors: [:], limit: 128)
                        changed = changed || !removed.isEmpty
                        if removed.count < 128 { break }
                        await Task.yield()
                    }
                    while !Task.isCancelled {
                        // Reclaim older local copies already verified on Mac and settled; playback streams on-demand from Mac.
                        let reclaimed = try await self.archive.pruneUploadedMacAudio(
                            keepRecentSeconds: 3600,
                            maxUploadedLocalBytes: 128 * 1024 * 1024,
                            limit: 128
                        )
                        changed = changed || !reclaimed.isEmpty
                        if reclaimed.count < 128 { break }
                        await Task.yield()
                    }
                    _ = try? await self.archive.pruneReconcileRequests(keepPerSourcePerState: 64, batchLimit: 2_000)
                    var compactedVersions = 0
                    var hasMoreTranscriptCompaction = false
                    for batchIndex in 0..<12 {
                        guard !Task.isCancelled else { return }
                        let compacted = (try? await self.archive.compactTranscriptHistoryBatch(limit: 4)) ?? 0
                        compactedVersions += compacted
                        if compacted < 4 {
                            hasMoreTranscriptCompaction = false
                            break
                        }
                        if batchIndex == 11 {
                            hasMoreTranscriptCompaction = true
                        }
                        await Task.yield()
                    }
                    if compactedVersions > 0 {
                        try? await self.archive.reclaimCompactedTranscriptStorage(fullVacuum: false)
                    }
                    _ = try? await self.archive.reclaimFreelistStorage()
                    self.lastAudioMaintenance = Date()
                    if self.obsoleteArtifactsRemoved { self.audioMaintenanceFailure = nil }
                    if changed { await self.library.refresh() }
                    if hasMoreTranscriptCompaction, self.isForeground, !Task.isCancelled {
                        self.scheduleAudioMaintenanceFollowUp()
                    }
                } catch is CancellationError { return }
                catch {
                    self.lastAudioMaintenance = Date()
                    self.audioMaintenanceFailure = String(localized: "储存整理未完成：\(error.localizedDescription)")
                }
            } while self.audioMaintenanceRequested && !Task.isCancelled
        }
    }

    private func scheduleAudioMaintenanceFollowUp() {
        guard audioMaintenanceFollowUp == nil else { return }
        audioMaintenanceFollowUp = Task(priority: .utility) { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.audioMaintenanceFollowUp = nil
            guard self.isForeground else { return }
            self.requestAudioMaintenance(force: true)
        }
    }

    func delete(sessionID: UUID) async throws {
        await playback.stop()
        let wasMacOwned = (try? await archive.macAuthoritativeSessionIDs().contains(sessionID)) ?? false
        let preDeleteRemoteLibraryID = try? await archive.remoteSourceLibraryID(forSession: sessionID)
        let preDeleteSummary = try? await archive.recordingSummary(sessionID: sessionID)
        do { _ = try await archive.deleteSession(id: sessionID) }
        catch {
            receiver.clearDeletedStatus(sessionID: sessionID)
            library.removeCachedRecording(sessionID)
            try await invalidatePendingContexts()
            await library.refresh()
            throw error
        }
        if wasMacOwned, let summary = preDeleteSummary {
            await remoteAgent.context?.tombstoneMacSession(
                sessionID,
                generation: summary.generation,
                version: summary.transcriptVersion,
                recordedAt: summary.recordedAt,
                libraryID: preDeleteRemoteLibraryID
            )
        }
        receiver.clearDeletedStatus(sessionID: sessionID)
        library.removeCachedRecording(sessionID)
        try await invalidatePendingContexts()
        await library.refresh()
        await receiver.reconcile()
        earphone?.requestDelivery()
    }

    func resolveFiles(_ issue: RecordingFileIssue, choosing action: RecordingFileRecoveryAction) async throws {
        await playback.stop()
        do {
            let result = try await archive.resolveRecordingFiles(issue, choosing: action)
            if case .deleted = result {
                receiver.clearDeletedStatus(sessionID: issue.sessionID)
                library.removeCachedRecording(issue.sessionID)
            }
            try await invalidatePendingContexts()
            await receiver.reconcile()
            await refresh()
        } catch {
            if action == .deleteRecording {
                receiver.clearDeletedStatus(sessionID: issue.sessionID)
                library.removeCachedRecording(issue.sessionID)
                try await invalidatePendingContexts()
            }
            await refresh()
            throw error
        }
    }

    private func invalidatePendingContexts() async throws {
        remoteAgent.sourcesChanged()
    }
}

/// Bridges `AudioPlaybackController` and `EarphoneCaptureRuntime` with a fixed, idempotent lease ID
/// and synchronous ownership flag so `stop()`, `pause()`, or rapid `play(A) -> play(B)` during
/// `acquireAudioSessionLease`'s `awaitYieldShutdown` suspension window can never leak an orphan lease.
@MainActor
final class PlaybackEarphoneLeaseBridge {
    private let playbackEarphoneLeaseID = UUID()
    private var isPlaybackHoldingEarphoneLease = false

    func bind(playback: AudioPlaybackController, earphone: EarphoneCaptureRuntime) {
        earphone.onWillClaimAudioSession = { [weak playback] in
            await playback?.stop(deactivateImmediately: true)
        }
        playback.sessionWillActivate = { [weak self, weak earphone] in
            guard let self, let earphone else { return }
            self.isPlaybackHoldingEarphoneLease = true
            await earphone.acquireAudioSessionLease(id: self.playbackEarphoneLeaseID)
            if !self.isPlaybackHoldingEarphoneLease {
                earphone.releaseAudioSessionLease(self.playbackEarphoneLeaseID)
            }
        }
        playback.sessionDidDeactivate = { [weak self, weak playback, weak earphone] in
            if earphone?.isActive == true {
                playback?.deactivateHardwareSessionImmediately()
            }
            guard let self else { return }
            self.isPlaybackHoldingEarphoneLease = false
            earphone?.releaseAudioSessionLease(self.playbackEarphoneLeaseID)
        }
    }
}

import Foundation
import os
import MoMoArchive
import MoMoContracts
import MoMoLink
import WatchConnectivity

@MainActor
final class PhoneReceiveCoordinator {
    private let archive: ArchiveStore
    private let controls: ControlInbox
    private let identity: ReceiverIdentity
    private var transport: WatchConnectivityTransport?
    private var localSyncServer: LocalSyncServer?
    private var active = false
    private(set) var peerState: LinkPeerState = .notPaired
    private(set) var currentWatchStatus: WatchStatusObservation?
    private var selectedWatchContext: SelectedWatchContext?
    private var pendingWatchStatusSequence: UInt64 = 0
    private var selectedWatchWatermark: StatusSnapshot?
    private var statusDeletionGeneration: UInt64 = 0
    private var draining = false
    private var requested = false
    private var submittingResponseID: UUID?
    private var submissionFailed = false
    private var controlFailures = LinkControlFailureState()
    private let recoverySleep: @Sendable (Duration) async throws -> Void
    private var recoveryTask: Task<Void, Never>?
    private var recoveryID: UUID?
    private var recoveryBackoff = LinkRetryBackoff()
    private var previousPendingCount: Int?
    private var replayPendingControls = false
    private var receiverIdentityDispatch = ReceiverIdentityDispatchState()
    private var receiptCursor: Int64 = 0
    private var replayReceiptSweep = false
    private var replaySweepWrapped = false
    private var pendingInboxRecovery = false
    private var lastChangedNotificationUptime: Double = -.infinity
    private var coalescedChangedTask: Task<Void, Never>?
    private var pendingCoalescedChanged = false
    private var backgroundSyncRelease: (@Sendable () -> Void)?
    private var backgroundSyncHoldTask: Task<Void, Never>?
    private var backgroundSyncHoldID: UUID?
    private var statusPublishTask: Task<Void, Never>?
    private var statusPublishRequested = false
    private var statusPublishRefreshRequested = false
    private let logger = Logger(subsystem: "com.momoagent.ios", category: "WatchStatus")
    var beginBackgroundSyncGrant: (() -> (@Sendable () -> Void)?)?
    var onChanged: @MainActor () async -> Void = {}
    var onAudioReceived: @MainActor (UUID) -> Void = { _ in }
    var onStatusChanged: @MainActor () async -> Void = {}
    var onCurrentWatchStatusChanged: @MainActor (WatchStatusObservation?) -> Void = { _ in }
    var onStatusFailure: @MainActor (String?) -> Void = { _ in }
    var onFailure: @MainActor (String) -> Void = { _ in }
    var onSyncFailure: @MainActor (String?) -> Void = { _ in }

    init(archive: ArchiveStore, controls: ControlInbox, identity: ReceiverIdentity,
         recoverySleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.archive = archive
        self.controls = controls
        self.identity = identity
        self.recoverySleep = recoverySleep
    }

    deinit {
        recoveryTask?.cancel()
        coalescedChangedTask?.cancel()
        backgroundSyncHoldTask?.cancel()
        statusPublishTask?.cancel()
        backgroundSyncRelease?()
    }

    func attach(_ transport: WatchConnectivityTransport) {
        self.transport = transport
        peerState = transport.peerState
    }
    func attachLocalSync(_ server: LocalSyncServer?) { self.localSyncServer = server }
    func ensureLocalSyncListening() { localSyncServer?.ensureListening() }
    var selectedWatchSourceDeviceID: UUID? { selectedWatchWatermark?.sourceDeviceID }

    func holdBackgroundSyncWindow(seconds: TimeInterval = 15) {
        if backgroundSyncRelease == nil {
            backgroundSyncRelease = beginBackgroundSyncGrant?()
        }
        guard backgroundSyncRelease != nil else { return }
        backgroundSyncHoldTask?.cancel()
        let id = UUID()
        backgroundSyncHoldID = id
        let waitNanoseconds = UInt64(max(1.0, seconds) * 1_000_000_000)
        backgroundSyncHoldTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: waitNanoseconds)
            guard !Task.isCancelled, let self, self.backgroundSyncHoldID == id else { return }
            self.releaseBackgroundSyncWindow()
        }
    }

    func releaseBackgroundSyncWindow() {
        backgroundSyncHoldTask?.cancel()
        backgroundSyncHoldTask = nil
        backgroundSyncHoldID = nil
        let release = backgroundSyncRelease
        backgroundSyncRelease = nil
        release?()
    }

    func noteDirectChunkCommitted(chunkID: UUID) {
        holdBackgroundSyncWindow(seconds: 15)
        onAudioReceived(chunkID)
        scheduleCoalescedChanged(minimumInterval: 2.0)
    }

    func noteReceiptsAppliedFromLocalSync(_ items: [ReceiptApplied]) async {
        holdBackgroundSyncWindow(seconds: 5)
        for item in items {
            try? confirmControlDelivery(.receipt(item.receipt))
        }
        if let batch = try? ControlMessage.packReceipts(items.map(\.receipt)) {
            try? confirmControlDelivery(batch)
        }
        for message in controlFailures.failedMessages {
            if (try? await archive.controlWasApplied(message)) == true {
                try? confirmControlDelivery(message)
            }
        }
        await publishStatus()
        await scheduleAutomaticRecovery()
    }

    private func scheduleCoalescedChanged(minimumInterval: Double) {
        let nowUptime = Double(DispatchTime.now().uptimeNanoseconds) * 1e-9
        let elapsed = nowUptime - lastChangedNotificationUptime
        if elapsed >= minimumInterval, coalescedChangedTask == nil {
            lastChangedNotificationUptime = nowUptime
            pendingCoalescedChanged = false
            coalescedChangedTask = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.onChanged()
                try? await self.archive.writeSyncDiagnostic(minimumInterval: 600, skipIfUnchanged: true)
                self.coalescedChangedTask = nil
                if self.pendingCoalescedChanged {
                    self.pendingCoalescedChanged = false
                    self.scheduleCoalescedChanged(minimumInterval: minimumInterval)
                }
            }
            return
        }
        pendingCoalescedChanged = true
        guard coalescedChangedTask == nil else { return }
        let waitSeconds = max(0.2, minimumInterval - max(0, elapsed))
        coalescedChangedTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(waitSeconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.coalescedChangedTask = nil
            guard self.pendingCoalescedChanged else { return }
            self.pendingCoalescedChanged = false
            self.lastChangedNotificationUptime = Double(DispatchTime.now().uptimeNanoseconds) * 1e-9
            await self.onChanged()
            try? await self.archive.writeSyncDiagnostic(minimumInterval: 600, skipIfUnchanged: true)
        }
    }

    /// Handles any Watch control bound to a mismatched `(receiverDeviceID, libraryInstanceID)`
    /// in one place: schedules receiver-identity replay, drains the stale control, and surfaces
    /// a clear status hint for reconcile mismatches.
    private func handleMismatchedReceiverControl(_ message: ControlMessage, removing: Bool) -> Bool {
        guard let target = message.targetedReceiverIdentity,
              target.deviceID != identity.receiverDeviceID || target.libraryInstanceID != identity.libraryInstanceID else {
            return false
        }
        receiverIdentityDispatch.markReplayRequired()
        try? transport?.allowControlReplay(.receiverIdentity(identity))
        if removing { try? controls.remove(message) }
        if case .reconcileRequest = message {
            onStatusFailure(target.deviceID != identity.receiverDeviceID
                ? String(localized: "已忽略发给其他手机的对账请求，将发送本机接收身份。")
                : String(localized: "手表的对账请求属于旧资料库，将发送当前资料库身份。"))
        }
        return true
    }

    /// Answers interactive Watch control requests over `replyHandler` even while a staged companion update reports `companionNotInstalled`.
    /// When outbound WatchConnectivity (`transferUserInfo` / `updateApplicationContext`) is blocked by `peerState != .available`,
    /// also applies incoming receipt acknowledgements inline and chains/piggybacks up to `ReceiptBatchLimits.maximumItems` pending
    /// receipts onto the reply so already-deployed Watch builds drain queued receipts without requiring matching app versions.
    func inlineControlReply(for message: ControlMessage) async -> ControlMessage? {
        holdBackgroundSyncWindow(seconds: 15)
        if let transport { peerState = transport.peerState }
        if handleMismatchedReceiverControl(message, removing: true) {
            return .receiverIdentity(identity)
        }
        switch message {
        case .reconcileRequest(let request):
            do {
                let response = try await archive.receiveReconcileRequest(request)
                // Interactive replyHandler directly delivers the ReconcileResponse to Watch; marking it
                // submitted prevents reconcile() from flooding WatchConnectivity transferUserInfo with
                // hundreds of duplicate responses ahead of outbound receipts. If the reply is lost in
                // transit, Watch retains its reconciliation_round.request_id and retries the request.
                try await archive.markReconcileResponseSubmitted(messageID: response.messageID)
                try? controls.remove(message)
                return .reconcileResponse(response)
            } catch {
                logger.error("Inline reconcile reply deferred: \(String(describing: error), privacy: .public)")
                return nil
            }
        case .receiptApplied(let value):
            guard peerState != .available else { return nil }
            return await applyInlineReceipts([value], removing: message)
        case .receiptAppliedBatch(let batch):
            guard peerState != .available else { return nil }
            return await applyInlineReceipts(batch.items, removing: message)
        case .epochEnded(let value): return await nextInlineCompanionReply(sourceDeviceID: value.sourceDeviceID)
        case .epochInterrupted(let value): return await nextInlineCompanionReply(sourceDeviceID: value.sourceDeviceID)
        case .captureMark(let value): return await nextInlineCompanionReply(sourceDeviceID: value.sourceDeviceID)
        case .deleteApplied(let value): return await nextInlineCompanionReply(sourceDeviceID: value.deviceID)
        default:
            return nil
        }
    }

    private func nextInlineCompanionReply(sourceDeviceID: UUID) async -> ControlMessage? {
        guard peerState != .available else { return nil }
        if let receipts = await nextInlinePendingReceiptReply(sourceDeviceID: sourceDeviceID) { return receipts }
        return receiverConfigurationIsApplied ? nil : .receiverIdentity(identity)
    }

    @discardableResult
    private func dispatchReceiverIdentity(on transport: WatchConnectivityTransport, allowReplay: Bool) throws -> Bool {
        let message = ControlMessage.receiverIdentity(identity)
        if allowReplay { try transport.allowControlReplay(message) }
        let routes = try transport.transferControlRoutes(message)
        let background = routes.background == .submitted || routes.background == .alreadySubmitted
        let interactive = routes.interactive == .submitted || routes.interactive == .alreadySubmitted
        if background || interactive {
            receiverIdentityDispatch.markDispatched(
                epoch: selectedWatchContext?.epoch,
                isReachable: transport.isReachable,
                includesBackgroundRoute: background)
            return true
        }
        return false
    }

    private func applyInlineReceipts(_ items: [ReceiptApplied], removing message: ControlMessage) async -> ControlMessage? {
        do {
            var sourceDeviceID: UUID?
            for item in items {
                if let resolved = try? await archive.sourceDeviceID(for: item.receipt) {
                    sourceDeviceID = resolved
                    break
                }
            }
            guard let sourceDeviceID else { return nil }
            _ = try await archive.applyReceipts(items)
            for item in items {
                try? confirmControlDelivery(.receipt(item.receipt))
            }
            if items.count > 1, let packed = try? ControlMessage.packReceipts(items.map(\.receipt)) {
                try? confirmControlDelivery(packed)
            }
            try? controls.remove(message)
            return await nextInlinePendingReceiptReply(sourceDeviceID: sourceDeviceID)
        } catch {
            logger.error("Inline receipt acknowledgement reply deferred: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    private func nextInlinePendingReceiptReply(sourceDeviceID: UUID) async -> ControlMessage? {
        do {
            let page = try await archive.pendingReceiptPage(
                after: 0,
                limit: ReceiptBatchLimits.maximumItems,
                sourceDeviceID: sourceDeviceID)
            guard !page.entries.isEmpty else { return nil }
            return try ControlMessage.packReceipts(page.entries.map(\.receipt))
        } catch {
            logger.notice("Inline pending receipt reply deferred: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    func receive(_ event: LinkEvent) async {
        if let transport { peerState = transport.peerState }
        switch event {
        case .audioBlockCommitted(let chunkID):
            holdBackgroundSyncWindow(seconds: 15)
            onAudioReceived(chunkID)
            scheduleCoalescedChanged(minimumInterval: 1.5)
        case .filePreserved, .controlPreserved:
            holdBackgroundSyncWindow(seconds: 15)
        case .statusRefreshRequested:
            holdBackgroundSyncWindow(seconds: 15)
            await publishStatus(refreshObservation: true)
            return
        case .selectedWatchChanged(let context):
            await selectWatch(context)
            return
        case .selectedWatchStatusReceived(let snapshot, let origin, let context):
            let previousSource = selectedWatchWatermark?.sourceDeviceID
            await selectWatch(context)
            let mayPresent = context.canPresentStatus(origin: origin)
                && selectedWatchContext?.epoch == context.epoch
                && context.sequence > pendingWatchStatusSequence
            if mayPresent { pendingWatchStatusSequence = context.sequence }
            await receiveStatus(snapshot, origin: origin, context: context)
            let watchHasPendingChunks: Bool = {
                guard origin != .restoredApplicationContext,
                      case .watch(let report) = snapshot.payload else { return false }
                return report.pendingChunkCount > 0
            }()
            if watchHasPendingChunks {
                holdBackgroundSyncWindow(seconds: 15)
            }
            if selectedWatchWatermark?.sourceDeviceID != previousSource
                || (watchHasPendingChunks && (beginBackgroundSyncGrant != nil || localSyncServer != nil)) {
                await publishStatus(refreshObservation: true)
                await reconcile()
            }
            return
        case .selectedWatchStatusFailed(let failure, let context):
            await selectWatch(context)
            logger.error("Watch status decoding failed: \(failure.domain, privacy: .public) / \(failure.code)")
            guard context.canExchangeLiveStatus, selectedWatchContext?.epoch == context.epoch,
                  context.sequence > pendingWatchStatusSequence else { return }
            pendingWatchStatusSequence = context.sequence
            onStatusFailure(String(localized: "手表状态暂时无法更新，请稍后重试。"))
            return
        case .statusReceived(let snapshot, let origin):
            // Unscoped reports are history only. A remote payload cannot select the active Watch.
            await receiveStatus(snapshot, origin: origin, context: nil)
            return
        case .activationChanged(let state):
            active = state == .activated
            if active {
                receiverIdentityDispatch.markReplayRequired()
                localSyncServer?.ensureListening()
                transport?.requestPeerStatus(viewing: false, passive: true)
            }
        case .failed(let failure): reportTransportFailure(failure, context: String(localized: "设备传输失败"))
        case .controlTransportFinished(let message, let failure):
            if case .stopCapture = message {
                if failure != nil {
                    try? transport?.stopRetryingControl(message)
                } else {
                    try? confirmControlDelivery(message)
                    transport?.requestPeerStatus(viewing: false, passive: false)
                }
                return
            }
            if message == .receiverIdentity(identity), failure != nil {
                receiverIdentityDispatch.markReplayRequired()
            }
            do {
                if message == .receiverIdentity(identity), receiverConfigurationIsApplied {
                    try confirmControlDelivery(message)
                    await reconcile()
                    return
                }
                if try await retireForeignControlFailure(message) {
                    await reconcile()
                    return
                }
                let applied = try await archive.controlWasApplied(message)
                // Recheck the transport proof after the actor hop. An inbox reply may
                // have confirmed this exact command while the older failure was suspended.
                let preserved = try transport?.controlDeliveryIsConfirmed(message) ?? false
                if applied || preserved {
                    if case .reconcileResponse(let response) = message {
                        try await archive.markReconcileResponseSubmitted(messageID: response.messageID)
                    }
                    try confirmControlDelivery(message)
                    await reconcile()
                    return
                }
            } catch { onFailure(String(localized: "无法核对同步指令回执：\(error.localizedDescription)")); return }
            if let failure {
                if case .reconcileResponse(let response) = message {
                    if submittingResponseID == response.messageID { submissionFailed = true }
                    do {
                        if try await requeueResponse(response) == .superseded {
                            await reconcile()
                            return
                        }
                    }
                    catch {
                        onFailure(String(localized: "无法保存设备对账重试：\(error.localizedDescription)"))
                        return
                    }
                }
                logger.error("Control transfer failed: \(failure.domain, privacy: .public) / \(failure.code)")
            }
            do {
                try controlFailures.didFinish(message, failure: failure)
                publishControlFailure()
            } catch { onFailure(String(localized: "无法核对同步指令状态：\(error.localizedDescription)")) }
        default: break
        }
        await reconcile()
    }

    private func receiveStatus(_ snapshot: StatusSnapshot, origin: StatusReceptionOrigin,
                               context: SelectedWatchContext?) async {
        let deletionGeneration = statusDeletionGeneration
        do {
            let result = try await archive.receiveWatchStatusReport(snapshot, restored: origin == .restoredApplicationContext)
            guard deletionGeneration == statusDeletionGeneration else { return }
            let presentable = context.map { isPresentable($0, origin: origin) } ?? false
            if let context, presentable {
                guard let observation = result.observation else {
                    setCurrentStatus(nil)
                    return
                }
                if let previous = selectedWatchWatermark,
                   previous.sourceDeviceID == observation.snapshot.sourceDeviceID,
                   previous.sourceStoreInstanceID == observation.snapshot.sourceStoreInstanceID {
                    guard observation.snapshot.revision >= previous.revision else { return }
                    if observation.snapshot.revision == previous.revision {
                        guard observation.snapshot == previous else { throw ArchiveStatusError.conflictingRevision }
                        onStatusFailure(nil)
                        return // A duplicate never renews a cached report's freshness.
                    }
                }
                if let directory = context.directoryURL {
                    try SelectedWatchStatusFile.write(observation.snapshot, directory: directory, libraryID: archive.libraryInstanceID)
                }
                setSelectedWatchWatermark(observation.snapshot)
                setCurrentStatus(origin == .restoredApplicationContext
                    ? WatchStatusObservation(snapshot: observation.snapshot, observedAt: nil, restored: true) : observation)
                if receiverConfigurationIsApplied { try confirmControlDelivery(.receiverIdentity(identity)) }
            }
            if presentable { onStatusFailure(nil) }
            if result.changed { await onStatusChanged() }
        } catch ArchiveStatusError.receiverMismatch {
            guard deletionGeneration == statusDeletionGeneration, let context, isPresentable(context, origin: origin) else { return }
            receiverIdentityDispatch.markReplayRequired()
            let dispatched: Bool = {
                guard active, let transport, transport.canSendToPeer else { return false }
                return (try? dispatchReceiverIdentity(on: transport, allowReplay: true)) ?? false
            }()
            if !dispatched {
                onStatusFailure(String(localized: "手表连接身份尚未发送，请稍后重试。"))
            }
        } catch {
            logger.error("Watch status rejected: \(String(describing: error), privacy: .public)")
            guard deletionGeneration == statusDeletionGeneration, let context, isPresentable(context, origin: origin) else { return }
            onStatusFailure(String(localized: "手表状态暂时无法更新，请稍后重试。"))
        }
    }

    @discardableResult private func advanceSelection(_ context: SelectedWatchContext) -> Bool {
        guard context.sequence > (selectedWatchContext?.sequence ?? 0) else { return false }
        let changed = selectedWatchContext?.epoch != context.epoch
        selectedWatchContext = context
        peerState = context.peerState
        if changed {
            pendingWatchStatusSequence = 0
            receiverIdentityDispatch.markReplayRequired()
            setSelectedWatchWatermark(nil)
            setCurrentStatus(nil)
            onStatusFailure(nil)
        }
        return changed
    }

    private func selectWatch(_ context: SelectedWatchContext) async {
        guard advanceSelection(context), context.isAvailable, let directory = context.directoryURL else { return }
        let deletionGeneration = statusDeletionGeneration
        do {
            guard let cached = try SelectedWatchStatusFile.read(directory: directory, libraryID: archive.libraryInstanceID) else { return }
            let result = try await archive.receiveWatchStatusReport(cached, restored: true)
            guard deletionGeneration == statusDeletionGeneration,
                  selectedWatchContext?.epoch == context.epoch, pendingWatchStatusSequence == 0,
                  let observation = result.observation else { return }
            setSelectedWatchWatermark(observation.snapshot)
            setCurrentStatus(WatchStatusObservation(snapshot: observation.snapshot, observedAt: nil, restored: true))
        } catch {
            guard deletionGeneration == statusDeletionGeneration,
                  selectedWatchContext?.epoch == context.epoch, pendingWatchStatusSequence == 0 else { return }
            onStatusFailure(String(localized: "当前手表的上次状态暂时无法读取，请在手表上打开 App 更新。"))
        }
    }

    private func isPresentable(_ context: SelectedWatchContext, origin: StatusReceptionOrigin) -> Bool {
        selectedWatchContext?.epoch == context.epoch
            && pendingWatchStatusSequence == context.sequence
            && context.canPresentStatus(origin: origin)
    }

    private func setSelectedWatchWatermark(_ snapshot: StatusSnapshot?) {
        if selectedWatchWatermark?.sourceDeviceID != snapshot?.sourceDeviceID {
            receiptCursor = 0
            replayReceiptSweep = true
            replaySweepWrapped = false
        }
        selectedWatchWatermark = snapshot
    }

    private func setCurrentStatus(_ observation: WatchStatusObservation?) {
        var previousActivity: WatchCaptureActivity?
        if let previous = currentWatchStatus, case .watch(let report) = previous.snapshot.payload { previousActivity = report.activity }
        if let observation, case .watch(let report) = observation.snapshot.payload, previousActivity != report.activity {
            logger.notice("Watch capture observation: \(report.activity.rawValue, privacy: .public), build=\(observation.snapshot.sourceBuild, privacy: .public), restored=\(observation.restored)")
        }
        currentWatchStatus = observation
        onCurrentWatchStatusChanged(observation)
    }

    func clearDeletedStatus(sessionID: UUID) {
        // Archive validation can finish before its MainActor continuation; invalidate those outstanding reads too.
        statusDeletionGeneration &+= 1
        guard let observation = currentWatchStatus, case .watch(let status) = observation.snapshot.payload,
              status.sessionID == sessionID else { return }
        setCurrentStatus(nil)
    }

    func reconcile() async {
        // Receiving a background file is not a user viewing live Watch status.
        requested = true
        pendingInboxRecovery = true
        guard !draining else { return }
        draining = true
        var checkedRecovery = false
        // Until both local inboxes have been checked, cancellation cannot mean that no work remains.
        defer {
            draining = false
            if !checkedRecovery {
                Task { @MainActor [weak self] in await self?.scheduleAutomaticRecovery() }
            }
        }
        while requested {
            checkedRecovery = false
            guard !Task.isCancelled else { return }
            requested = false
            pendingInboxRecovery = true
            var contentsChanged = false
            var notifiedFirstAccepted = false
            do {
                // Release the shared Inbox lock between bounded pages so a live WC reply can persist promptly.
                let batch = try controls.loadBackgroundPage(limit: 32)
                if batch.hasMore { requested = true }
                if let failure = batch.failures.first { onFailure(failure) }
                for message in batch.messages {
                    guard !Task.isCancelled else { return }
                    if handleMismatchedReceiverControl(message, removing: true) { continue }
                    do {
                        switch message {
                        case .receiptApplied(let value):
                            try await archive.applyReceipt(value)
                            try confirmControlDelivery(.receipt(value.receipt))
                        case .receiptAppliedBatch(let batch):
                            _ = try await archive.applyReceipts(batch.items)
                            for item in batch.items {
                                try confirmControlDelivery(.receipt(item.receipt))
                            }
                            if let packed = try? ControlMessage.packReceipts(batch.items.map(\.receipt)) {
                                try confirmControlDelivery(packed)
                            }
                        case .deleteApplied(let value): try await archive.applyDeletionAcknowledgement(value)
                        case .epochEnded(let value): try await archive.receiveEpochEnd(value); contentsChanged = true
                        case .epochInterrupted(let value): try await archive.receiveEpochInterruption(value); contentsChanged = true
                        case .captureMark(let value): try await archive.receiveMark(value); contentsChanged = true
                        case .reconcileRequest(let value):
                            let response = try await archive.receiveReconcileRequest(value)
                            try transport?.allowControlReplay(.reconcileResponse(response))
                        default: throw PhoneReceiveError.unexpectedControl
                        }
                        try controls.remove(message)
                    } catch {
                        onFailure(String(localized: "一条设备同步消息尚未处理：\(error.localizedDescription)"))
                    }
                }
            } catch { onFailure(String(localized: "无法读取设备同步消息：\(error.localizedDescription)")) }
            var committedChunkIDs: [UUID] = []
            do {
                let inboxPageLimit = 64
                let listed = try await archive.listPendingInboxItems(limit: inboxPageLimit + 1)
                if listed.count > inboxPageLimit {
                    requested = true
                }
                // Process bounded pages so outbound receipts/reconcile responses and live transcription
                // are never starved behind a large inbox. Keep Receipt/ReceiveResult strictly synchronous
                // and out of async suspension frames.
                for item in listed.prefix(inboxPageLimit) {
                    guard !Task.isCancelled else { return }
                    var shouldNotifyChangedNow = false
                    do {
                        switch try await archive.commitInboxItemForCoordinator(item) {
                        case .missing:
                            contentsChanged = true
                            onFailure(String(localized: "已接收的原音文件缺失，请在资料库检查。"))
                        case .accepted(let acceptedID):
                            let chunkUUID = acceptedID.uuidValue
                            committedChunkIDs.append(chunkUUID)
                            contentsChanged = true
                            onAudioReceived(chunkUUID)
                            let nowUptime = Double(DispatchTime.now().uptimeNanoseconds) * 1e-9
                            if (!notifiedFirstAccepted && nowUptime - lastChangedNotificationUptime >= 2.0)
                                || nowUptime - lastChangedNotificationUptime >= 4.0 {
                                notifiedFirstAccepted = true
                                lastChangedNotificationUptime = nowUptime
                                shouldNotifyChangedNow = true
                            }
                        case .duplicate(let duplicateID):
                            committedChunkIDs.append(duplicateID.uuidValue)
                        case .ignored:
                            break
                        }
                    } catch {
                        // A failed repair can already have marked the original unavailable.
                        contentsChanged = true
                        onFailure(String(localized: "音频尚未接收完成：\(error.localizedDescription)"))
                    }
                    if shouldNotifyChangedNow {
                        contentsChanged = false
                        await onChanged()
                    }
                }
            } catch { onFailure(String(localized: "音频收件处理未完成：\(error.localizedDescription)")) }
            do {
                let hasPendingControls = try controls.hasPending()
                let hasPendingAudio = !(try await archive.listPendingInboxItems(limit: 1)).isEmpty
                pendingInboxRecovery = hasPendingControls || hasPendingAudio
            } catch {
                pendingInboxRecovery = true
                onFailure(String(localized: "本机同步收件尚未核对：\(error.localizedDescription)"))
            }
            do {
                if active, let transport, transport.canSendToPeer {
                    let replay = replayPendingControls
                    replayPendingControls = false
                    if replay, !replayReceiptSweep {
                        replayReceiptSweep = true
                        replaySweepWrapped = false
                    }
                    if receiverConfigurationIsApplied {
                        receiverIdentityDispatch.markApplied(isReachable: transport.isReachable)
                        try confirmControlDelivery(.receiverIdentity(identity))
                    } else {
                        let decision = receiverIdentityDispatch.evaluate(
                            epoch: selectedWatchContext?.epoch,
                            isReachable: transport.isReachable)
                        if decision.shouldSend {
                            _ = try dispatchReceiverIdentity(on: transport, allowReplay: decision.allowReplay)
                        }
                    }
                    if selectedWatchWatermark == nil, (try? await archive.pendingReceiptCount(sourceDeviceID: nil)) ?? 0 > 0 {
                        transport.requestPeerStatus(viewing: false, passive: true)
                    }
                    if transport.canSendBackground {
                        try transport.refreshControlQueue()
                    }
                    for deletion in try await archive.pendingDeletions() {
                        let message = ControlMessage.deleteSession(deletion)
                        if replay { try transport.allowControlReplay(message) }
                        let routes = try transport.transferControlRoutes(message, refreshQueue: false)
                        if routes.background == .deferred && routes.interactive != .submitted && routes.interactive != .alreadySubmitted { break }
                    }
                    if !committedChunkIDs.isEmpty {
                        let urgentMessages = try await archive.urgentReceiptControlMessages(
                            forChunkIDs: committedChunkIDs,
                            sourceDeviceID: selectedWatchWatermark?.sourceDeviceID)
                        for urgent in urgentMessages {
                            try transport.allowControlReplay(urgent)
                            let allowInteractive = transport.interactiveOutstandingControlCount < 2
                            _ = try transport.transferControlRoutes(urgent, refreshQueue: false, allowInteractive: allowInteractive)
                        }
                    }
                    await submitPendingControls(submit: { message in
                        switch message {
                        case .receipt, .receiptBatch:
                            let allowInteractive = transport.interactiveOutstandingControlCount == 0
                            if !allowInteractive, transport.outstandingControlBytes > 6 * 1024 {
                                return (.deferred, .deferred)
                            }
                            return try transport.transferControlRoutes(message, refreshQueue: false, allowInteractive: allowInteractive)
                        default:
                            return try transport.transferControlRoutes(message, refreshQueue: false, allowInteractive: true)
                        }
                    },
                        replay: { try transport.allowControlReplay($0) }, retrying: transport.hasDueControlRetries)
                }
            } catch { reportTransportFailure(TransportFailure(error), context: String(localized: "设备同步尚未完成")) }
            do {
                for message in controlFailures.failedMessages {
                    if try await retireForeignControlFailure(message) { continue }
                    if try await archive.controlWasApplied(message) { try confirmControlDelivery(message) }
                }
            } catch { onFailure(String(localized: "无法核对同步指令回执：\(error.localizedDescription)")) }
            if contentsChanged {
                let nowUptime = Double(DispatchTime.now().uptimeNanoseconds) * 1e-9
                if !requested && (!notifiedFirstAccepted || nowUptime - lastChangedNotificationUptime >= 2.0) {
                    lastChangedNotificationUptime = nowUptime
                    await onChanged()
                } else if !requested {
                    scheduleCoalescedChanged(minimumInterval: 2.0)
                } else {
                    lastChangedNotificationUptime = nowUptime
                    await onChanged()
                }
            }
            await publishStatus()
            await scheduleAutomaticRecovery()
            checkedRecovery = true
        }
    }

    private func confirmControlDelivery(_ message: ControlMessage) throws {
        try transport?.confirmControlDelivery(message)
        try controlFailures.didFinish(message, failure: nil)
        publishControlFailure()
    }

    // A fresh selected-Watch report confirms this configuration value, never any file or unrelated command.
    private var receiverConfigurationIsApplied: Bool {
        guard selectedWatchContext?.canExchangeLiveStatus == true, let observation = currentWatchStatus,
              !observation.restored, observation.observedAt != nil,
              case .watch(let value) = observation.snapshot.payload else { return false }
        return value.receiverLibraryInstanceID == identity.libraryInstanceID
    }

    private func retireForeignControlFailure(_ message: ControlMessage) async throws -> Bool {
        guard let source = selectedWatchWatermark?.sourceDeviceID else { return false }
        let messageSource: UUID?
        switch message {
        case .receipt(let receipt): messageSource = try await archive.sourceDeviceID(for: receipt)
        case .receiptBatch(let batch): messageSource = try await archive.sourceDeviceID(for: batch)
        case .reconcileResponse(let response): messageSource = response.sourceDeviceID
        default: return false
        }
        guard let messageSource, messageSource != source,
              selectedWatchWatermark?.sourceDeviceID == source else { return false }
        try transport?.stopRetryingControl(message)
        try controlFailures.didFinish(message, failure: nil)
        publishControlFailure()
        return true
    }

    /// Requests Apple Watch to stop recording when iPhone or Bluetooth earphone takes over.
    /// Sends interactively when reachable for immediate feedback; queues a session-scoped
    /// background control only if Watch was last known to be active and is currently unreachable.
    func requestWatchStopCapture(takeoverDevice: CaptureDevice, now: Date = Date()) async -> WatchStopRequestResult {
        let report: WatchCaptureStatus? = {
            guard let observation = currentWatchStatus, case .watch(let value) = observation.snapshot.payload else { return nil }
            return value
        }()
        let watchKnownActive: Bool = {
            guard let observation = currentWatchStatus, let report else { return false }
            let active = report.activity == .recording || report.activity == .preparing || report.activity == .interrupted || report.activity == .paused
            guard active else { return false }
            if observation.restored {
                return now.timeIntervalSince(observation.snapshot.sampledAt) <= 12 * 3_600
            }
            return true
        }()
        let watchConfirmedIdle: Bool = {
            guard let observation = currentWatchStatus, let report,
                  !observation.restored, let observedAt = observation.observedAt else { return false }
            let age = now.timeIntervalSince(observedAt)
            return (-5...30).contains(age) && (report.activity == .idle || report.activity == .stopped)
        }()
        let targetSessionID = watchKnownActive ? report?.sessionID : nil
        guard let transport, transport.canSendToPeer else {
            return WatchStopRequestResult(
                outcome: watchKnownActive ? .watchUnsupportedOrUnconfirmed : .notNeeded,
                targetSessionID: targetSessionID
            )
        }
        if watchConfirmedIdle {
            return WatchStopRequestResult(outcome: .notNeeded, targetSessionID: nil)
        }
        if !watchKnownActive && !transport.isReachable {
            return WatchStopRequestResult(outcome: .notNeeded, targetSessionID: nil)
        }
        let command = StopCapture(
            receiverDeviceID: identity.receiverDeviceID,
            libraryInstanceID: identity.libraryInstanceID,
            targetSessionID: targetSessionID,
            requestedAt: now,
            takeoverDevice: takeoverDevice.rawValue
        )
        do {
            let delivery = try await transport.sendUrgentControl(
                .stopCapture(command),
                fallbackToBackground: watchKnownActive
            )
            switch delivery {
            case .delivered:
                transport.requestPeerStatus(viewing: true, passive: false)
                return WatchStopRequestResult(
                    outcome: watchKnownActive ? .stoppedWatch : .notNeeded,
                    targetSessionID: targetSessionID
                )
            case .queuedForBackground:
                return WatchStopRequestResult(outcome: .queuedForOfflineWatch, targetSessionID: targetSessionID)
            case .rejected, .peerUnavailable:
                return WatchStopRequestResult(
                    outcome: watchKnownActive ? .watchUnsupportedOrUnconfirmed : .notNeeded,
                    targetSessionID: targetSessionID
                )
            }
        } catch {
            logger.error("Remote Watch stop request failed: \(String(describing: error), privacy: .public)")
            return WatchStopRequestResult(
                outcome: watchKnownActive ? .watchUnsupportedOrUnconfirmed : .notNeeded,
                targetSessionID: targetSessionID
            )
        }
    }

    func dismissFailures() {
        controlFailures.dismissCurrentFailures()
        onSyncFailure(nil)
    }

    private func publishControlFailure() {
        onSyncFailure(controlFailures.failure(where: { !isTransientTransportFailure($0) }).map {
            String(localized: "设备同步暂未完成，正在自动重试：\($0.diagnosticDescription)")
        })
    }

    private func isTransientTransportFailure(_ failure: TransportFailure) -> Bool {
        WatchConnectivityTransport.isTransientChannelFailure(failure)
    }

    private func reportTransportFailure(_ failure: TransportFailure, context: String) {
        if failure.domain == "Swift.CancellationError" || isTransientTransportFailure(failure) {
            logger.notice("Watch connectivity transient failure; sync retained for retry: \(failure.domain, privacy: .public) / \(failure.code)")
            return
        }
        onFailure("\(context)：\(failure.diagnosticDescription)")
    }

    // One response per pass leaves capacity for receipts, including while its interactive route is retrying.
    func submitPendingControls(
        submit: (ControlMessage) throws -> (background: ControlSubmissionResult, interactive: ControlSubmissionResult),
        replay: (ControlMessage) throws -> Void,
        retrying: Bool
    ) async {
        guard let source = selectedWatchWatermark?.sourceDeviceID else { return }
        do {
            if let response = try await archive.pendingReconcileResponses(limit: 1, sourceDeviceID: source).first,
               selectedWatchWatermark?.sourceDeviceID == source {
                let admission = try await submitResponse(response, submit: submit)
                if admission == .submitted || admission == .alreadySubmitted { requested = true }
            }
        } catch is CancellationError { return }
        catch { reportTransportFailure(TransportFailure(error), context: String(localized: "设备对账尚未完成")) }
        do { try await submitReceiptPage(submit: submit, replay: replay, retrying: retrying) }
        catch is CancellationError { return }
        catch { reportTransportFailure(TransportFailure(error), context: String(localized: "录音接收回执尚未发送")) }
    }

    private func submitReceiptPage(
        submit: (ControlMessage) throws -> (background: ControlSubmissionResult, interactive: ControlSubmissionResult),
        replay: (ControlMessage) throws -> Void,
        retrying: Bool
    ) async throws {
        guard let source = selectedWatchWatermark?.sourceDeviceID else { return }
        let startingCursor = receiptCursor
        for failedMessage in controlFailures.failedMessages {
            guard selectedWatchWatermark?.sourceDeviceID == source else { return }
            let matchesSource: Bool
            switch failedMessage {
            case .receipt(let receipt):
                matchesSource = (try? await archive.sourceDeviceID(for: receipt)) == source
            case .receiptBatch(let batch):
                matchesSource = (try? await archive.sourceDeviceID(for: batch)) == source
            default:
                matchesSource = false
            }
            guard matchesSource, !(try await archive.controlWasApplied(failedMessage)) else { continue }
            if replayReceiptSweep { try replay(failedMessage) }
            let routes = try submit(failedMessage)
            guard routes.background != .deferred || routes.interactive == .submitted || routes.interactive == .alreadySubmitted else { return }
        }
        // Scan forward through already-submitted batches without resetting cursor to 0 on deferral,
        // and emit at most one newly submitted batch per pass so transport completion paces draining.
        var scannedPages = 0
        while scannedPages < 64 {
            scannedPages += 1
            let page = try await archive.pendingReceiptPage(
                after: receiptCursor,
                limit: ReceiptBatchLimits.maximumItems,
                sourceDeviceID: source)
            guard selectedWatchWatermark?.sourceDeviceID == source else { return }
            if !page.entries.isEmpty {
                let message = try ControlMessage.packReceipts(page.entries.map(\.receipt))
                if replayReceiptSweep { try replay(message) }
                let routes = try submit(message)
                guard routes.background != .deferred || routes.interactive == .submitted || routes.interactive == .alreadySubmitted else {
                    return
                }
                receiptCursor = page.scannedThrough
                if routes.background == .submitted || routes.interactive == .submitted {
                    if !page.hasMore {
                        finishReceiptSweepAtEnd(startingCursor: startingCursor, retrying: retrying)
                    }
                    return
                }
            }
            if page.hasMore {
                receiptCursor = page.scannedThrough
            } else {
                finishReceiptSweepAtEnd(startingCursor: startingCursor, retrying: retrying)
                return
            }
        }
        requested = true
    }

    private func finishReceiptSweepAtEnd(startingCursor: Int64, retrying: Bool) {
        receiptCursor = 0
        if replayReceiptSweep {
            if startingCursor == 0 || replaySweepWrapped {
                replayReceiptSweep = false
                replaySweepWrapped = false
            } else {
                replaySweepWrapped = true
                requested = true
            }
        } else if startingCursor != 0, retrying {
            requested = true
        }
    }

    private func submitResponse(_ response: ReconcileResponse,
        submit: (ControlMessage) throws -> (background: ControlSubmissionResult, interactive: ControlSubmissionResult)
    ) async throws -> ControlSubmissionResult {
        submittingResponseID = response.messageID
        submissionFailed = false
        defer { submittingResponseID = nil; submissionFailed = false }
        let admission = try submit(.reconcileResponse(response)).background
        guard admission != .deferred, admission != .retryLater else { return admission }
        try await archive.markReconcileResponseSubmitted(messageID: response.messageID)
        // A failure callback may re-enter while the submitted-state write is awaiting the archive actor.
        if submissionFailed { try await requeueResponse(response) }
        return admission
    }

    @discardableResult private func requeueResponse(_ response: ReconcileResponse) async throws -> ReconcileResponseRequeueResult {
        let result = try await archive.requeueReconcileResponse(response)
        if result == .superseded {
            let message = ControlMessage.reconcileResponse(response)
            try transport?.stopRetryingControl(message)
            try controlFailures.didFinish(message, failure: nil)
            publishControlFailure()
            logger.notice("Retired failed response superseded by a persisted replacement; response=\(response.messageID.uuidString, privacy: .public)")
        }
        return result
    }

    private func scheduleAutomaticRecovery() async {
        var pending: Int?
        do {
            let sourceDeviceID = selectedWatchWatermark?.sourceDeviceID
            // When WCSession is live with no selected Watch watermark, submitPendingControls() cannot
            // dispatch per-source receipts or reconcile responses for inactive historical Watches;
            // keep recovery scoped to actionable local work so dead Watch rows never spin a 5-min loop.
            let skipUnscopedPeerBacklog = active && transport != nil && sourceDeviceID == nil
            let receipts = skipUnscopedPeerBacklog
                ? 0
                : try await archive.pendingReceiptCount(sourceDeviceID: sourceDeviceID)
            let deletions = try await archive.pendingDeletions().count
            let responses = skipUnscopedPeerBacklog
                ? 0
                : try await archive.pendingReconcileResponseCount(
                    sourceDeviceID: sourceDeviceID)
            pending = receipts + deletions + responses + (pendingInboxRecovery ? 1 : 0)
        } catch { onFailure(String(localized: "同步待办尚未读取：\(error.localizedDescription)")) }
        // A failed read leaves the work state unknown, not empty. Keep one bounded recovery task.
        if pending == 0 && transport?.hasRetryableControls != true {
            recoveryTask?.cancel(); recoveryTask = nil; recoveryID = nil
            previousPendingCount = 0; recoveryBackoff.reset()
            return
        }
        if let pending, let previousPendingCount, pending < previousPendingCount {
            recoveryTask?.cancel(); recoveryTask = nil; recoveryID = nil
            recoveryBackoff.reset()
        }
        if let pending { previousPendingCount = pending }
        guard recoveryTask == nil else { return }
        let id = UUID()
        var delay = recoveryBackoff.nextDelay()
        if let hint = transport?.nextRetryDelay(), hint > 0 {
            delay = min(delay, max(1, hint.rounded(.up)))
        }
        recoveryID = id
        recoveryTask = Task { @MainActor [weak self, recoverySleep] in
            do { try await recoverySleep(.seconds(delay)) }
            catch is CancellationError { return }
            catch {
                guard let self, self.recoveryID == id else { return }
                self.recoveryTask = nil; self.recoveryID = nil
                self.onFailure(String(localized: "自动同步重试尚未安排：\(error.localizedDescription)"))
                return
            }
            guard !Task.isCancelled, let self, self.recoveryID == id else { return }
            self.recoveryTask = nil; self.recoveryID = nil
            self.replayPendingControls = true
            await self.reconcile()
        }
    }

    func publishStatus(refreshObservation: Bool = false) async {
        statusPublishRequested = true
        statusPublishRefreshRequested = statusPublishRefreshRequested || refreshObservation
        if let existing = statusPublishTask {
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.statusPublishTask = nil }
            while self.statusPublishRequested {
                let refresh = self.statusPublishRefreshRequested
                self.statusPublishRequested = false
                self.statusPublishRefreshRequested = false
                await self.performPublishStatus(refreshObservation: refresh)
            }
        }
        statusPublishTask = task
        await task.value
    }

    private func performPublishStatus(refreshObservation: Bool) async {
        do { try await archive.writeSyncDiagnostic(minimumInterval: 600, skipIfUnchanged: !refreshObservation) }
        catch { logger.notice("Receive diagnostic deferred: \(String(describing: error), privacy: .public)") }
        if active {
            // Keep LocalSyncServer listening even when WCSession reports `companionNotInstalled`
            // during a staged Watch update so Watch's `statusRequest` replies carry a live Wi-Fi endpoint.
            localSyncServer?.ensureListening()
        }
        guard active, let transport, transport.canSendToPeer else { return }
        do {
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "development"
            let endpoint: LocalSyncEndpoint?
            if refreshObservation, let localSyncServer {
                endpoint = await localSyncServer.awaitCurrentEndpoint()
            } else {
                endpoint = localSyncServer?.currentEndpoint()
            }
            let snapshot = try await archive.phoneStatus(sourceBuild: build, sourceDeviceID: selectedWatchWatermark?.sourceDeviceID,
                localSync: endpoint, refreshObservation: refreshObservation)
            guard active, transport.canSendToPeer else { return }
            try transport.updateStatus(snapshot)
        } catch { reportTransportFailure(TransportFailure(error), context: String(localized: "手机处理状态尚未同步")) }
    }
}

/// Prevents duplicate `WCSession.transferUserInfo(receiverIdentity)` bursts while unreachable
/// in the same `SelectedWatchContext.epoch`, while still replaying on new epochs, transport
/// failures, explicit mismatch/unbound triggers, or a `false -> true` reachability transition.
struct ReceiverIdentityDispatchState: Equatable, Sendable {
    private var dispatchedEpoch: UUID?
    private var dispatchedWithoutEpoch = false
    private var dispatchedBackgroundRoute = false
    private var needsReplay = true
    private var lastObservedReachable = false

    init() {}

    mutating func markReplayRequired() {
        dispatchedEpoch = nil
        dispatchedWithoutEpoch = false
        dispatchedBackgroundRoute = false
        needsReplay = true
    }

    mutating func markApplied(isReachable: Bool) {
        dispatchedEpoch = nil
        dispatchedWithoutEpoch = false
        dispatchedBackgroundRoute = false
        needsReplay = false
        lastObservedReachable = isReachable
    }

    mutating func evaluate(epoch: UUID?, isReachable: Bool) -> (shouldSend: Bool, allowReplay: Bool) {
        if !isReachable {
            lastObservedReachable = false
        }
        let becameReachable = isReachable && !lastObservedReachable
        if needsReplay {
            return (true, true)
        }
        if becameReachable {
            return (true, true)
        }
        // If only the interactive foreground route succeeded (background queue was full/deferred)
        // and reachability has since dropped, enqueue a durable background transferUserInfo copy.
        if !isReachable && !dispatchedBackgroundRoute {
            return (true, true)
        }
        if let epoch {
            if dispatchedEpoch != epoch {
                return (true, true)
            }
            return (false, false)
        }
        if !dispatchedWithoutEpoch {
            return (true, true)
        }
        return (false, false)
    }

    mutating func markDispatched(epoch: UUID?, isReachable: Bool, includesBackgroundRoute: Bool = true) {
        dispatchedEpoch = epoch
        dispatchedWithoutEpoch = (epoch == nil)
        dispatchedBackgroundRoute = includesBackgroundRoute
        needsReplay = false
        lastObservedReachable = isReachable
    }
}

enum PhoneReceiveError: Error { case unexpectedControl }

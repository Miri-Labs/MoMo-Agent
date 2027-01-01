import Foundation

/// Mutually exclusive audio sync routes from Apple Watch to iPhone.
/// Future direct Watch→Mac/Relay upload can be added as another route without rewriting scheduling.
public enum WatchSyncRoute: String, Equatable, Sendable {
    /// Direct Wi-Fi HTTP bulk sync (inline durable Receipt + /v1/reconcile + /v1/receipts-applied); independent of WCSession.isReachable.
    case localSync
    /// Active reachable 44 KiB binary sendMessage streaming (inline durable Receipt, deterministic per-frame timeout).
    case audioBlock
    /// Unreachable (or legacy peer) 1–2 slot WCSession.transferFile fallback queue with bounded single-slot stall rotation.
    case backgroundFileFallback
    /// No audio channel should submit right now (batching, cooling down, waiting for next rotation window, or caught up).
    case idle
}

public struct WatchSyncRouteInput: Equatable, Sendable {
    public var isConnectivityGrant: Bool
    public var isReachable: Bool
    public var canSendBackground: Bool
    public var hasBoundReceiver: Bool
    public var hasPhoneStatus: Bool
    public var phoneSupportsAudioBlocks: Bool
    public var hasLocalSyncEndpoint: Bool
    public var localSyncCoolingDown: Bool
    public var localSyncActive: Bool
    public var audioBlockActive: Bool
    public var audioBlockCoolingDown: Bool
    public var hasAdmittedAudio: Bool
    public var pendingChunkCount: Int
    public var invalidLocalSyncChunkCount: Int
    public var phonePendingReceiptCount: Int
    public var hasLocalPendingReceipts: Bool
    public var fallbackQueueStalled: Bool
    public var canAdmitMoreFallbackFiles: Bool
    public var fallbackRotationDue: Bool

    public init(
        isConnectivityGrant: Bool = false,
        isReachable: Bool,
        canSendBackground: Bool = true,
        hasBoundReceiver: Bool,
        hasPhoneStatus: Bool,
        phoneSupportsAudioBlocks: Bool,
        hasLocalSyncEndpoint: Bool = false,
        localSyncCoolingDown: Bool = false,
        localSyncActive: Bool = false,
        audioBlockActive: Bool = false,
        audioBlockCoolingDown: Bool = false,
        hasAdmittedAudio: Bool,
        pendingChunkCount: Int,
        invalidLocalSyncChunkCount: Int = 0,
        phonePendingReceiptCount: Int = 0,
        hasLocalPendingReceipts: Bool = false,
        fallbackQueueStalled: Bool = false,
        canAdmitMoreFallbackFiles: Bool = true,
        fallbackRotationDue: Bool = false
    ) {
        self.isConnectivityGrant = isConnectivityGrant
        self.isReachable = isReachable
        self.canSendBackground = canSendBackground
        self.hasBoundReceiver = hasBoundReceiver
        self.hasPhoneStatus = hasPhoneStatus
        self.phoneSupportsAudioBlocks = phoneSupportsAudioBlocks
        self.hasLocalSyncEndpoint = hasLocalSyncEndpoint
        self.localSyncCoolingDown = localSyncCoolingDown
        self.localSyncActive = localSyncActive
        self.audioBlockActive = audioBlockActive
        self.audioBlockCoolingDown = audioBlockCoolingDown
        self.hasAdmittedAudio = hasAdmittedAudio
        self.pendingChunkCount = pendingChunkCount
        self.invalidLocalSyncChunkCount = invalidLocalSyncChunkCount
        self.phonePendingReceiptCount = phonePendingReceiptCount
        self.hasLocalPendingReceipts = hasLocalPendingReceipts
        self.fallbackQueueStalled = fallbackQueueStalled
        self.canAdmitMoreFallbackFiles = canAdmitMoreFallbackFiles
        self.fallbackRotationDue = fallbackRotationDue
    }
}

/// UI-free transport route and pacing policy derived strictly from physical link, queue, and power state.
public enum WatchSyncPlanner {
    public static let localBulkAudioThreshold = 6
    public static let localBulkReceiptThreshold = 32
    public static let fallbackRecheckInterval: TimeInterval = 300
    public static let reconciliationInterval: TimeInterval = 300

    public struct ReconciliationTiming: Equatable, Sendable {
        public let roundInterval: TimeInterval
        public let graceInterval: TimeInterval

        public init(roundInterval: TimeInterval, graceInterval: TimeInterval) {
            self.roundInterval = roundInterval
            self.graceInterval = graceInterval
        }

        public func isDue(now: TimeInterval, lastRoundAt: TimeInterval, oldestSubmissionAt: TimeInterval?) -> Bool {
            now - lastRoundAt >= roundInterval
                && (oldestSubmissionAt.map { now - $0 >= graceInterval } ?? true)
        }
    }

    public static func eligibleDirectChunkCount(pendingChunkCount: Int, invalidLocalSyncChunkCount: Int = 0) -> Int {
        max(0, pendingChunkCount - max(0, invalidLocalSyncChunkCount))
    }

    /// Never subtracts outstanding BLE transferFile counts so 0-byte stalled slots cannot mask Wi-Fi recovery.
    public static func shouldTriggerLocalBulkSync(
        hasAdmittedAudio: Bool,
        pendingChunkCount: Int,
        invalidLocalSyncChunkCount: Int = 0,
        phonePendingReceiptCount: Int,
        hasLocalPendingReceipts: Bool = true
    ) -> Bool {
        let eligibleChunks = eligibleDirectChunkCount(
            pendingChunkCount: pendingChunkCount,
            invalidLocalSyncChunkCount: invalidLocalSyncChunkCount
        )
        let receiptBacklog = hasLocalPendingReceipts ? phonePendingReceiptCount : 0
        return (hasAdmittedAudio && eligibleChunks >= localBulkAudioThreshold)
            || receiptBacklog >= localBulkReceiptThreshold
    }

    /// Selects the single active audio sync channel.
    /// Direct Wi-Fi LocalSync (>=6 chunks or >=32 receipts) runs independently of WCSession.isReachable so screen-off
    /// audio sessions still drain over shared Wi-Fi. Reachable peers fall through to AudioBlock and never enqueue new
    /// transferFile copies (except legacy peers). Unreachable peers use 1–2 slot transferFile fallback with bounded
    /// single-slot rotation (15m -> 30m -> 60m) when `wcd` stalls at 0 bytes.
    public static func selectRoute(_ input: WatchSyncRouteInput) -> WatchSyncRoute {
        if input.localSyncActive { return .localSync }
        if input.audioBlockActive { return .audioBlock }

        let eligibleDirect = eligibleDirectChunkCount(
            pendingChunkCount: input.pendingChunkCount,
            invalidLocalSyncChunkCount: input.invalidLocalSyncChunkCount
        )
        let modernOrHandshakingPeer = !input.hasPhoneStatus || input.phoneSupportsAudioBlocks

        if !input.isConnectivityGrant,
           input.hasBoundReceiver,
           input.hasLocalSyncEndpoint,
           !input.localSyncCoolingDown,
           shouldTriggerLocalBulkSync(
               hasAdmittedAudio: input.hasAdmittedAudio,
               pendingChunkCount: input.pendingChunkCount,
               invalidLocalSyncChunkCount: input.invalidLocalSyncChunkCount,
               phonePendingReceiptCount: input.phonePendingReceiptCount,
               hasLocalPendingReceipts: input.hasLocalPendingReceipts
           ) {
            return .localSync
        }

        if input.isReachable {
            if !input.isConnectivityGrant,
               input.hasAdmittedAudio,
               eligibleDirect > 0,
               input.hasBoundReceiver,
               input.phoneSupportsAudioBlocks {
                return input.audioBlockCoolingDown ? .idle : .audioBlock
            }
            if modernOrHandshakingPeer {
                return .idle
            }
        }

        guard input.hasAdmittedAudio,
              input.canSendBackground,
              input.fallbackRotationDue || input.canAdmitMoreFallbackFiles else {
            return .idle
        }
        return .backgroundFileFallback
    }

    /// Physical power/capture batching only: battery recording batches 5 minutes; charging/manual flush sends immediately.
    /// RecordingStore already flushes automatically when an epoch ends (pause/stop) or a mark is placed.
    public static func shouldFlushAudioBatch(
        connectivityGrant: Bool,
        isChargingOrFull: Bool,
        explicitFlush: Bool
    ) -> Bool {
        explicitFlush || (!connectivityGrant && isChargingOrFull)
    }

    public static func fileBacklogRecheckDelay(
        hasActionableAudio: Bool,
        hasAdmittedAudio: Bool,
        outstandingFileCount: Int,
        peerAvailable: Bool,
        isReachable: Bool,
        fallbackQueueStalled: Bool,
        fallbackRotationDelay: TimeInterval? = nil,
        hasCancellingFallback: Bool = false
    ) -> TimeInterval? {
        guard hasActionableAudio else { return nil }
        guard peerAvailable else { return fallbackRecheckInterval }
        guard hasAdmittedAudio, !isReachable, outstandingFileCount > 0 else {
            return nil
        }
        if fallbackQueueStalled {
            if hasCancellingFallback { return fallbackRecheckInterval }
            guard let fallbackRotationDelay, fallbackRotationDelay > 0 else { return nil }
            return max(1, fallbackRotationDelay.rounded(.up))
        }
        if let fallbackRotationDelay, fallbackRotationDelay > 0 {
            return min(fallbackRecheckInterval, max(1, fallbackRotationDelay.rounded(.up)))
        }
        return fallbackRecheckInterval
    }

    /// Bounded recheck delay for deferred route work (LocalSync Wi-Fi backoff regardless of WCSession.isReachable,
    /// plus reachable peer status handshake or AudioBlock cooldown) so Watch never stalls permanently in `.idle`.
    public static func deferredRouteRecheckDelay(
        for input: WatchSyncRouteInput,
        peerAvailable: Bool,
        localSyncRetryDelay: TimeInterval? = nil,
        audioBlockRetryDelay: TimeInterval? = nil
    ) -> TimeInterval? {
        guard peerAvailable, !input.isConnectivityGrant else { return nil }
        let eligibleDirect = eligibleDirectChunkCount(
            pendingChunkCount: input.pendingChunkCount,
            invalidLocalSyncChunkCount: input.invalidLocalSyncChunkCount
        )
        var delays: [TimeInterval] = []
        if let localSyncRetryDelay, localSyncRetryDelay > 0,
           !input.localSyncActive,
           input.hasBoundReceiver,
           input.hasLocalSyncEndpoint,
           shouldTriggerLocalBulkSync(
               hasAdmittedAudio: input.hasAdmittedAudio,
               pendingChunkCount: input.pendingChunkCount,
               invalidLocalSyncChunkCount: input.invalidLocalSyncChunkCount,
               phonePendingReceiptCount: input.phonePendingReceiptCount,
               hasLocalPendingReceipts: input.hasLocalPendingReceipts
           ) {
            delays.append(localSyncRetryDelay)
        }
        if input.isReachable {
            if input.hasAdmittedAudio, eligibleDirect > 0,
               (!input.hasBoundReceiver || !input.hasPhoneStatus) {
                delays.append(StatusRequestBudget.passiveInterval)
            }
            if let audioBlockRetryDelay, audioBlockRetryDelay > 0,
               !input.audioBlockActive,
               input.hasAdmittedAudio,
               eligibleDirect > 0,
               input.hasBoundReceiver,
               input.phoneSupportsAudioBlocks {
                delays.append(audioBlockRetryDelay)
            }
        }
        return delays.min()
    }

    public static func shouldRefreshPeerStatusForBacklog(
        hasAdmittedAudio: Bool,
        pendingChunkCount: Int,
        phoneStatusAge: TimeInterval?,
        hasLocalSync: Bool,
        isReachable: Bool
    ) -> Bool {
        guard isReachable, hasAdmittedAudio, pendingChunkCount > 0 else { return false }
        guard let phoneStatusAge else { return true }
        let stalenessThreshold: TimeInterval = hasLocalSync ? 180 : 120
        return pendingChunkCount >= localBulkAudioThreshold && phoneStatusAge >= stalenessThreshold
    }

    public static func reconciliationTiming(baseGraceInterval: TimeInterval = 90) -> ReconciliationTiming {
        ReconciliationTiming(
            roundInterval: reconciliationInterval,
            graceInterval: max(baseGraceInterval, reconciliationInterval)
        )
    }

    public static func shouldAllowInteractiveControl(
        phonePendingReceiptCount: Int = 0,
        isReachable: Bool = false,
        explicitReplay: Bool = false
    ) -> Bool {
        isReachable && (explicitReplay || phonePendingReceiptCount >= localBulkAudioThreshold)
    }

    public static func shouldAllowInteractiveReceiptBatch(
        connectivityGrant: Bool,
        isReachable: Bool
    ) -> Bool {
        !connectivityGrant && isReachable
    }

    public static func shouldDeferReceiptAppliedBatch(
        connectivityGrant: Bool,
        isChargingOrFull: Bool,
        isRecording: Bool,
        itemCount: Int,
        oldestAge: TimeInterval
    ) -> Bool {
        guard !connectivityGrant, !isChargingOrFull, isRecording else { return false }
        return itemCount < 5 && oldestAge < 300
    }
}

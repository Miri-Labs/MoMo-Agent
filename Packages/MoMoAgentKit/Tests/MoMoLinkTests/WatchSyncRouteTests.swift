import Foundation
import Testing
import MoMoContracts
@testable import MoMoLink

struct WatchSyncRouteTests {
    @Test func reachableModernPeerPrefersAudioBlockOverTransferFileAndNeverMixesChannels() {
        // 1–5 admitted chunks while reachable: exclusively AudioBlock, never transferFile.
        let fiveChunks = WatchSyncRouteInput(
            isReachable: true,
            hasBoundReceiver: true,
            hasPhoneStatus: true,
            phoneSupportsAudioBlocks: true,
            hasLocalSyncEndpoint: true,
            hasAdmittedAudio: true,
            pendingChunkCount: 5
        )
        #expect(WatchSyncPlanner.selectRoute(fiveChunks) == .audioBlock)

        // While AudioBlock is active, never launch LocalSync or transferFile concurrently.
        var activeBlock = fiveChunks
        activeBlock.pendingChunkCount = 12
        activeBlock.audioBlockActive = true
        #expect(WatchSyncPlanner.selectRoute(activeBlock) == .audioBlock)

        // While AudioBlock is cooling down and reachable, stay idle instead of dumping into transferFile.
        var coolingBlock = fiveChunks
        coolingBlock.audioBlockCoolingDown = true
        #expect(WatchSyncPlanner.selectRoute(coolingBlock) == .idle)

        // While initial phone status handshake is still pending and reachable, stay idle instead of transferFile.
        var handshaking = fiveChunks
        handshaking.hasPhoneStatus = false
        handshaking.phoneSupportsAudioBlocks = false
        handshaking.hasLocalSyncEndpoint = false
        #expect(WatchSyncPlanner.selectRoute(handshaking) == .idle)
    }

    @Test func reachableBacklogPrefersLocalSyncAndFallsThroughToAudioBlockOnCooldownOrMissingEndpoint() {
        let base = WatchSyncRouteInput(
            isReachable: true,
            hasBoundReceiver: true,
            hasPhoneStatus: true,
            phoneSupportsAudioBlocks: true,
            hasLocalSyncEndpoint: true,
            hasAdmittedAudio: true,
            pendingChunkCount: 6,
            fallbackQueueStalled: true // Even with stalled zombie BLE transfers, reachable Wi-Fi wins immediately.
        )
        #expect(WatchSyncPlanner.selectRoute(base) == .localSync)

        // While LocalSync is active, stay exclusive.
        var runningLocal = base
        runningLocal.localSyncActive = true
        #expect(WatchSyncPlanner.selectRoute(runningLocal) == .localSync)

        // If Wi-Fi probe fails and LocalSync backs off, immediately fall through to AudioBlock (not transferFile).
        var localCooling = base
        localCooling.localSyncCoolingDown = true
        #expect(WatchSyncPlanner.selectRoute(localCooling) == .audioBlock)

        // If phone is not on Wi-Fi (no LocalSync endpoint), immediately select AudioBlock.
        var noWiFi = base
        noWiFi.hasLocalSyncEndpoint = false
        #expect(WatchSyncPlanner.selectRoute(noWiFi) == .audioBlock)

        // Large receipt backlog alone (>=32 with local pending receipts) can trigger LocalSync even with 0 audio chunks.
        let receiptOnly = WatchSyncRouteInput(
            isReachable: true,
            hasBoundReceiver: true,
            hasPhoneStatus: true,
            phoneSupportsAudioBlocks: true,
            hasLocalSyncEndpoint: true,
            hasAdmittedAudio: false,
            pendingChunkCount: 0,
            phonePendingReceiptCount: 32,
            hasLocalPendingReceipts: true
        )
        #expect(WatchSyncPlanner.selectRoute(receiptOnly) == .localSync)
    }

    @Test func unreachableModePrefersDirectWiFiAndUsesBoundedSingleSlotFallbackRotationWhenOffline() throws {
        // Screen-off Watch (!isReachable) with shared Wi-Fi LocalSync endpoint and >=6 chunks MUST use .localSync
        // directly instead of stalling behind WCSession.isReachable (MOMO-32AJ-W9GY regression guard).
        let screenOffWiFi = WatchSyncRouteInput(
            isReachable: false,
            canSendBackground: true,
            hasBoundReceiver: true,
            hasPhoneStatus: true,
            phoneSupportsAudioBlocks: true,
            hasLocalSyncEndpoint: true,
            hasAdmittedAudio: true,
            pendingChunkCount: 10,
            fallbackQueueStalled: true,
            canAdmitMoreFallbackFiles: false
        )
        #expect(WatchSyncPlanner.selectRoute(screenOffWiFi) == .localSync)

        // Connectivity grants must still avoid spinning up Wi-Fi sockets even with a LocalSync endpoint.
        var grantWiFi = screenOffWiFi
        grantWiFi.isConnectivityGrant = true
        grantWiFi.canAdmitMoreFallbackFiles = true
        grantWiFi.fallbackQueueStalled = false
        #expect(WatchSyncPlanner.selectRoute(grantWiFi) == .backgroundFileFallback)

        // When Wi-Fi probe fails and LocalSync cools down (or phone has no Wi-Fi endpoint), fall through cleanly to BLE fallback.
        var offline = screenOffWiFi
        offline.localSyncCoolingDown = true
        offline.fallbackQueueStalled = false
        offline.canAdmitMoreFallbackFiles = true
        #expect(WatchSyncPlanner.selectRoute(offline) == .backgroundFileFallback)

        var noWiFi = screenOffWiFi
        noWiFi.hasLocalSyncEndpoint = false
        noWiFi.fallbackQueueStalled = false
        noWiFi.canAdmitMoreFallbackFiles = true
        #expect(WatchSyncPlanner.selectRoute(noWiFi) == .backgroundFileFallback)

        // Once 2 fallback slots are full and still healthy, stop admitting more and recheck every 300s (or earlier if 5m nears).
        var slotsFull = noWiFi
        slotsFull.canAdmitMoreFallbackFiles = false
        #expect(WatchSyncPlanner.selectRoute(slotsFull) == .idle)
        #expect(WatchSyncPlanner.fileBacklogRecheckDelay(
            hasActionableAudio: true, hasAdmittedAudio: true,
            outstandingFileCount: LinkSubmissionState.fallbackMaximumOutstandingFiles,
            peerAvailable: true, isReachable: false, fallbackQueueStalled: false
        ) == 300)
        #expect(WatchSyncPlanner.fileBacklogRecheckDelay(
            hasActionableAudio: true, hasAdmittedAudio: true,
            outstandingFileCount: LinkSubmissionState.fallbackMaximumOutstandingFiles,
            peerAvailable: true, isReachable: false, fallbackQueueStalled: false,
            fallbackRotationDelay: 120
        ) == 120)

        // Once the fallback queue stalls (0-byte >= 5m) with 2/2 slots full:
        // - Between rotation windows, route is .idle and recheck schedules the bounded backoff delay (10m -> 20m), never nil deadlock.
        var stalledWaiting = slotsFull
        stalledWaiting.fallbackQueueStalled = true
        stalledWaiting.fallbackRotationDue = false
        #expect(WatchSyncPlanner.selectRoute(stalledWaiting) == .idle)
        #expect(WatchSyncPlanner.fileBacklogRecheckDelay(
            hasActionableAudio: true, hasAdmittedAudio: true,
            outstandingFileCount: LinkSubmissionState.fallbackMaximumOutstandingFiles,
            peerAvailable: true, isReachable: false, fallbackQueueStalled: true,
            fallbackRotationDelay: 10 * 60
        ) == 600)
        #expect(WatchSyncPlanner.fileBacklogRecheckDelay(
            hasActionableAudio: true, hasAdmittedAudio: true,
            outstandingFileCount: LinkSubmissionState.fallbackMaximumOutstandingFiles,
            peerAvailable: true, isReachable: false, fallbackQueueStalled: true,
            fallbackRotationDelay: 20 * 60
        ) == 1_200)
        // While a rotated slot's cancel is still exiting wcd, keep a <=300s safety recheck without oversleeping earlier rotation.
        #expect(WatchSyncPlanner.fileBacklogRecheckDelay(
            hasActionableAudio: true, hasAdmittedAudio: true,
            outstandingFileCount: LinkSubmissionState.fallbackMaximumOutstandingFiles,
            peerAvailable: true, isReachable: false, fallbackQueueStalled: true,
            fallbackRotationDelay: nil, hasCancellingFallback: true
        ) == 300)
        #expect(WatchSyncPlanner.fileBacklogRecheckDelay(
            hasActionableAudio: true, hasAdmittedAudio: true,
            outstandingFileCount: LinkSubmissionState.fallbackMaximumOutstandingFiles,
            peerAvailable: true, isReachable: false, fallbackQueueStalled: true,
            fallbackRotationDelay: 0, hasCancellingFallback: true
        ) == 300)
        #expect(WatchSyncPlanner.fileBacklogRecheckDelay(
            hasActionableAudio: true, hasAdmittedAudio: true,
            outstandingFileCount: LinkSubmissionState.fallbackMaximumOutstandingFiles,
            peerAvailable: true, isReachable: false, fallbackQueueStalled: true,
            fallbackRotationDelay: 120, hasCancellingFallback: true
        ) == 120)
        #expect(WatchSyncPlanner.fileBacklogRecheckDelay(
            hasActionableAudio: true, hasAdmittedAudio: true,
            outstandingFileCount: LinkSubmissionState.fallbackMaximumOutstandingFiles,
            peerAvailable: true, isReachable: false, fallbackQueueStalled: true,
            fallbackRotationDelay: 600, hasCancellingFallback: true
        ) == 300)

        // When a bounded single-slot rotation window matures, selectRoute enters .backgroundFileFallback even with 2/2 full.
        var rotationDue = stalledWaiting
        rotationDue.fallbackRotationDue = true
        #expect(WatchSyncPlanner.selectRoute(rotationDue) == .backgroundFileFallback)

        // Once the cancelled slot exits wcd (1/2 open), allow admitting 1 fresh chunk even while the surviving slot is still stalled.
        var refillSlot = stalledWaiting
        refillSlot.canAdmitMoreFallbackFiles = true
        #expect(WatchSyncPlanner.selectRoute(refillSlot) == .backgroundFileFallback)

        // The moment reachability returns, bypass the stalled BLE queue immediately via LocalSync or AudioBlock.
        var recovered = stalledWaiting
        recovered.isReachable = true
        recovered.hasLocalSyncEndpoint = true
        #expect(WatchSyncPlanner.selectRoute(recovered) == .localSync)
        recovered.hasLocalSyncEndpoint = false
        #expect(WatchSyncPlanner.selectRoute(recovered) == .audioBlock)

        // Verify fallback active slot cap is 2 while total hard cap (including cancelling zombies) is 4.
        #expect(LinkSubmissionState.fallbackMaximumOutstandingFiles == 2)
        #expect(LinkSubmissionState.fallbackMaximumTotalOutstandingFiles == 4)
        var state = LinkSubmissionState(
            maximumOutstandingFiles: LinkSubmissionState.fallbackMaximumOutstandingFiles,
            maximumTotalOutstandingFiles: LinkSubmissionState.fallbackMaximumTotalOutstandingFiles
        )
        state.update(activation: .activated, isReachable: false)
        let e1 = try makeEnvelope()
        let e2 = try makeEnvelope()
        let e3 = try makeEnvelope()
        let e4 = try makeEnvelope()
        let e5 = try makeEnvelope()
        #expect(try state.reserve(e1, now: 0) == .submitted)
        #expect(try state.reserve(e2, now: 1) == .submitted)
        #expect(try state.reserve(e3, now: 2) == .deferred)

        // Retiring e1 while wcd keeps e1 in outstandingFileTransfers frees 1 active slot immediately!
        state.retireFileAttempt(chunkID: e1.manifest.chunkID)
        try state.reconcile([e1, e2], now: 300)
        #expect(state.activeOutstandingCount == 1)
        #expect(state.totalOutstandingCount == 2)
        #expect(try state.precheckReservation(e1, now: 301) == .alreadySubmitted)
        #expect(try state.reserve(e3, now: 301) == .submitted)
        #expect(state.activeOutstandingCount == 2)
        #expect(state.totalOutstandingCount == 3)
        #expect(try state.reserve(e4, now: 302) == .deferred)

        // Retiring e2 while both e1 and e2 remain zombies admits e4 up to total hard cap 4.
        state.retireFileAttempt(chunkID: e2.manifest.chunkID)
        try state.reconcile([e1, e2, e3], now: 900)
        #expect(state.activeOutstandingCount == 1)
        #expect(state.totalOutstandingCount == 3)
        #expect(try state.reserve(e4, now: 901) == .submitted)
        #expect(state.activeOutstandingCount == 2)
        #expect(state.totalOutstandingCount == 4)

        // Even if e3 is retired, total hard cap (4) prevents unbounded wcd queue growth until wcd evicts a zombie.
        state.retireFileAttempt(chunkID: e3.manifest.chunkID)
        try state.reconcile([e1, e2, e3, e4], now: 2_100)
        #expect(state.activeOutstandingCount == 1)
        #expect(state.totalOutstandingCount == 4)
        #expect(try state.reserve(e5, now: 2_101) == .deferred)

        // The moment wcd drops zombie e1 (total 3 < 4), e5 is admitted cleanly and e1 is pruned from retiring.
        try state.reconcile([e2, e3, e4], now: 2_200)
        #expect(state.activeOutstandingCount == 1)
        #expect(state.totalOutstandingCount == 3)
        #expect(try state.reserve(e5, now: 2_201) == .submitted)
        #expect(state.activeOutstandingCount == 2)
        #expect(state.totalOutstandingCount == 4)
    }

    @Test func unattendedBatteryBatchingAndLegacyPeerCompatibilityArePreservedWithoutUIGates() {
        // Inside 5-minute unattended battery window (hasAdmittedAudio == false), even reachable with 5 chunks stays idle.
        let batching = WatchSyncRouteInput(
            isReachable: true,
            hasBoundReceiver: true,
            hasPhoneStatus: true,
            phoneSupportsAudioBlocks: true,
            hasLocalSyncEndpoint: true,
            hasAdmittedAudio: false,
            pendingChunkCount: 6
        )
        #expect(WatchSyncPlanner.selectRoute(batching) == .idle)
        #expect(!WatchSyncPlanner.shouldRefreshPeerStatusForBacklog(
            hasAdmittedAudio: false, pendingChunkCount: 6, phoneStatusAge: nil, hasLocalSync: false, isReachable: true
        ))

        // Batch flush depends strictly on physical power or explicit flush, never UI visibility.
        #expect(!WatchSyncPlanner.shouldFlushAudioBatch(connectivityGrant: false, isChargingOrFull: false, explicitFlush: false))
        #expect(WatchSyncPlanner.shouldFlushAudioBatch(connectivityGrant: false, isChargingOrFull: true, explicitFlush: false))
        #expect(!WatchSyncPlanner.shouldFlushAudioBatch(connectivityGrant: true, isChargingOrFull: true, explicitFlush: false))
        #expect(WatchSyncPlanner.shouldFlushAudioBatch(connectivityGrant: false, isChargingOrFull: false, explicitFlush: true))

        // Legacy iPhone without AudioBlock support still falls back to transferFile even while reachable.
        let legacyPhone = WatchSyncRouteInput(
            isReachable: true,
            canSendBackground: true,
            hasBoundReceiver: true,
            hasPhoneStatus: true,
            phoneSupportsAudioBlocks: false,
            hasLocalSyncEndpoint: false,
            hasAdmittedAudio: true,
            pendingChunkCount: 3
        )
        #expect(WatchSyncPlanner.selectRoute(legacyPhone) == .backgroundFileFallback)

        // All-invalid chunks never livelock direct routes.
        let allInvalid = WatchSyncRouteInput(
            isReachable: true,
            hasBoundReceiver: true,
            hasPhoneStatus: true,
            phoneSupportsAudioBlocks: true,
            hasLocalSyncEndpoint: true,
            hasAdmittedAudio: true,
            pendingChunkCount: 6,
            invalidLocalSyncChunkCount: 6
        )
        #expect(WatchSyncPlanner.selectRoute(allInvalid) == .idle)

        // Connectivity grant with reachable modern peer does not enqueue into wcd transferFile.
        let reachableGrant = WatchSyncRouteInput(
            isConnectivityGrant: true,
            isReachable: true,
            canSendBackground: true,
            hasBoundReceiver: true,
            hasPhoneStatus: true,
            phoneSupportsAudioBlocks: true,
            hasAdmittedAudio: true,
            pendingChunkCount: 4
        )
        #expect(WatchSyncPlanner.selectRoute(reachableGrant) == .idle)
    }

    @Test func deferredRouteRecheckPreventsPermanentIdleHangDuringHandshakeOrCooldownWhileKeepingBatteryQuiet() {
        // Missing phoneStatus while reachable with admitted audio must schedule a bounded 60s handshake retry
        // so a dropped initial status_request never strands Watch permanently in .idle.
        let handshaking = WatchSyncRouteInput(
            isReachable: true,
            hasBoundReceiver: true,
            hasPhoneStatus: false,
            phoneSupportsAudioBlocks: false,
            hasAdmittedAudio: true,
            pendingChunkCount: 4
        )
        #expect(WatchSyncPlanner.selectRoute(handshaking) == .idle)
        #expect(WatchSyncPlanner.deferredRouteRecheckDelay(for: handshaking, peerAvailable: true) == StatusRequestBudget.passiveInterval)

        // Missing boundReceiver while reachable with admitted audio also retries handshake at 60s.
        var unbound = handshaking
        unbound.hasBoundReceiver = false
        #expect(WatchSyncPlanner.deferredRouteRecheckDelay(for: unbound, peerAvailable: true) == StatusRequestBudget.passiveInterval)

        // Inside 5-min unattended battery batching window (hasAdmittedAudio == false), handshake stays quiet (nil).
        var batching = handshaking
        batching.hasAdmittedAudio = false
        #expect(WatchSyncPlanner.deferredRouteRecheckDelay(for: batching, peerAvailable: true) == nil)

        // All-invalid chunks never schedule a handshake or AudioBlock retry loop.
        var allInvalid = handshaking
        allInvalid.invalidLocalSyncChunkCount = 4
        #expect(WatchSyncPlanner.deferredRouteRecheckDelay(for: allInvalid, peerAvailable: true) == nil)

        // When both LocalSync and AudioBlock are cooling down, schedule the earliest retry delay.
        let coolingBoth = WatchSyncRouteInput(
            isReachable: true,
            hasBoundReceiver: true,
            hasPhoneStatus: true,
            phoneSupportsAudioBlocks: true,
            hasLocalSyncEndpoint: true,
            localSyncCoolingDown: true,
            audioBlockCoolingDown: true,
            hasAdmittedAudio: true,
            pendingChunkCount: 8
        )
        #expect(WatchSyncPlanner.selectRoute(coolingBoth) == .idle)
        #expect(WatchSyncPlanner.deferredRouteRecheckDelay(
            for: coolingBoth,
            peerAvailable: true,
            localSyncRetryDelay: 45,
            audioBlockRetryDelay: 12
        ) == 12)
        #expect(WatchSyncPlanner.deferredRouteRecheckDelay(
            for: coolingBoth,
            peerAvailable: true,
            localSyncRetryDelay: 15,
            audioBlockRetryDelay: 30
        ) == 15)

        // Unreachable peers still schedule LocalSync Wi-Fi backoff retries (independent of isReachable),
        // while ignoring reachable-only AudioBlock and interactive status handshake delays.
        var unreachable = coolingBoth
        unreachable.isReachable = false
        #expect(WatchSyncPlanner.deferredRouteRecheckDelay(
            for: unreachable,
            peerAvailable: true,
            localSyncRetryDelay: 60,
            audioBlockRetryDelay: 5
        ) == 60)
        unreachable.hasLocalSyncEndpoint = false
        #expect(WatchSyncPlanner.deferredRouteRecheckDelay(
            for: unreachable,
            peerAvailable: true,
            localSyncRetryDelay: 60,
            audioBlockRetryDelay: 5
        ) == nil)
    }

    private func makeEnvelope() throws -> ManifestEnvelope {
        try ManifestEnvelope(manifest: ChunkManifest(
            sessionID: UUID(), epochID: UUID(), sourceDeviceID: UUID(), sourceBuild: "route-tests",
            sequence: 0, frames: FrameRange(start: 0, count: 8), timebaseHz: 16_000,
            wallClockAnchor: Date(), timezoneOffset: 0, codec: .pcmInt16, sampleRate: 16_000,
            channels: 1, decodedFrameCount: 8, byteCount: 16,
            audioSHA256: ContentHash.sha256(Data(repeating: 0, count: 16)), sourceKind: .fixture
        ))
    }
}

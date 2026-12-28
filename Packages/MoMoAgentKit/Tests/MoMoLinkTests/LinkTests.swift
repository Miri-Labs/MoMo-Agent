import Foundation
import Testing
import MoMoContracts
import MoMoLink

private func linkEnvelope() throws -> ManifestEnvelope {
    try ManifestEnvelope(manifest: ChunkManifest(sessionID: UUID(), epochID: UUID(), sourceDeviceID: UUID(), sourceBuild: "test", sequence: 0, frames: FrameRange(start: 0, count: 8), timebaseHz: 16_000, wallClockAnchor: Date(timeIntervalSince1970: 0), timezoneOffset: 0, codec: .pcmInt16, sampleRate: 16_000, channels: 1, decodedFrameCount: 8, byteCount: 16, audioSHA256: ContentHash.sha256(Data(repeating: 0, count: 16)), sourceKind: .fixture))
}

@Test func unattendedRecoveryBacksOffAndProgressRestartsTheShortInterval() {
    var backoff = LinkRetryBackoff()
    #expect((0..<7).map { _ in backoff.nextDelay() } == [30, 60, 120, 240, 300, 300, 300])
    backoff.reset()
    #expect(backoff.nextDelay() == 30)
}

@Test func repairingAnUnreadableSystemQueuePreservesHealthyCopiesAndChannelCooldown() throws {
    let messages = (0..<3).map { _ in ControlMessage.deleteApplied(DeleteApplied(deletionID: UUID(), deviceID: UUID())) }
    var state = LinkControlSubmissionState()
    for message in messages { #expect(try state.reserve(message, now: 0) == .submitted) }
    try state.didFinish(messages[2], failed: true, channelFailure: true, now: 10)
    // The first SDK copy was cancelled after its metadata became unusable; its durable outbox remains.
    state.allowReplay()
    try state.reconcile([messages[1]])
    #expect(try state.reserve(messages[0], now: 20) == .deferred)
    #expect(try state.reserve(messages[1], now: 20) == .alreadySubmitted)
    #expect(try state.reserve(messages[0], now: 40) == .submitted)
    #expect(try state.reserve(messages[2], now: 40) == .deferred)
    #expect(try state.reserve(messages[1], now: 40) == .alreadySubmitted)
    try state.didFinish(messages[0], failed: false, now: 41)
    #expect(try state.reserve(messages[2], now: 41) == .submitted)
}

@Test func failedFileCoolsDownWithoutBlockingOtherFilesAndConfirmedTransfersStayComplete() throws {
    let failed = try linkEnvelope()
    var state = LinkSubmissionState()
    state.update(activation: .activated, isReachable: false)
    #expect(try state.reserve(failed, now: 100) == .submitted)
    state.didFinish(chunkID: failed.manifest.chunkID, failed: true, now: 100)
    #expect(state.hasRetryableFiles)
    #expect(try state.reserve(failed, now: 129) == .retryLater)
    let healthy = try (0..<4).map { _ in try linkEnvelope() }
    for file in healthy { #expect(try state.reserve(file, now: 101) == .submitted) }
    #expect(try state.reserve(failed, now: 130) == .deferred)
    state.didFinish(chunkID: healthy[0].manifest.chunkID, now: 130)
    #expect(try state.reserve(failed, now: 130) == .submitted)
    state.didFinish(chunkID: failed.manifest.chunkID, failed: true, now: 130)
    #expect(try state.reserve(failed, now: 189) == .retryLater)
    #expect(try state.reserve(failed, now: 190) == .submitted)
    state.didFinish(chunkID: failed.manifest.chunkID, now: 191)
    for file in [failed, healthy[0]] {
        try state.confirmFileDelivery(Receipt(receiverDeviceID: UUID(), libraryInstanceID: UUID(),
            chunkID: file.manifest.chunkID, audioSHA256: file.manifest.audioSHA256,
            manifestSHA256: file.manifestSHA256))
    }
    #expect(!state.hasRetryableFiles)
    #expect(try state.reserve(failed, now: 500) == .alreadySubmitted)
    #expect(try state.reserve(healthy[0], now: 500) == .alreadySubmitted)
}

@Test func dueFileRetriesSignalCursorRewindWhenBackoffOrReceiptDeadlineMatures() throws {
    let failed = try linkEnvelope()
    let unacknowledged = try linkEnvelope()
    var state = LinkSubmissionState()
    state.update(activation: .activated, isReachable: false)
    #expect(try state.reserve(failed, now: 100) == .submitted)
    #expect(try state.reserve(unacknowledged, now: 100) == .submitted)
    state.didFinish(chunkID: failed.manifest.chunkID, failed: true, now: 100)
    #expect(!state.hasDueFileRetries(now: 129))
    #expect(state.hasDueFileRetries(now: 130))
    #expect(try state.reserve(failed, now: 130) == .submitted)
    #expect(!state.hasDueFileRetries(now: 130))
    state.didFinish(chunkID: unacknowledged.manifest.chunkID, failed: false, now: 130)
    #expect(!state.hasDueFileRetries(now: 1_029))
    #expect(state.nextRetryDelay(now: 980) == 50)
    #expect(state.hasDueFileRetries(now: 1_030))
    #expect(try state.reserve(unacknowledged, now: 1_030) == .submitted)
    let explicitReplay = try linkEnvelope()
    #expect(try state.reserve(explicitReplay, now: 1_040) == .submitted)
    state.didFinish(chunkID: explicitReplay.manifest.chunkID, failed: false, now: 1_041)
    #expect(!state.hasDueFileRetries(now: 1_042))
    state.allowFileReplay(chunkIDs: [explicitReplay.manifest.chunkID])
    #expect(state.hasDueFileRetries(now: 1_042))
}

@Test func repeatedReconciliationCanReplayOnlyItsResponseWithoutDuplicatingQueuedControls() throws {
    let first = ControlMessage.deleteApplied(DeleteApplied(deletionID: UUID(), deviceID: UUID()))
    let second = ControlMessage.deleteApplied(DeleteApplied(deletionID: UUID(), deviceID: UUID()))
    var state = LinkControlSubmissionState()
    #expect(try state.reserve(first) == .submitted)
    #expect(try state.reserve(second) == .submitted)
    try state.didFinish(first, failed: false)
    try state.didFinish(second, failed: false)
    try state.allowReplay(first)
    #expect(try state.reserve(first) == .submitted)
    #expect(try state.reserve(second) == .alreadySubmitted)
    try state.allowReplay(first)
    #expect(try state.reserve(first) == .alreadySubmitted)
}

@Test func unreachablePhoneStillAllowsBackgroundFileSubmission() throws {
    let envelope = try linkEnvelope()
    var state = LinkSubmissionState()
    #expect(throws: LinkError.notActivated) { try state.shouldSubmit(envelope) }
    state.update(activation: .activated, isReachable: false)
    #expect(try state.shouldSubmit(envelope))
    #expect(try !state.shouldSubmit(envelope))
    #expect(throws: LinkError.notReachable) { try state.requireImmediateMessaging() }
    state.didFinish(chunkID: envelope.manifest.chunkID)
    #expect(try !state.shouldSubmit(envelope))
    state.allowFileReplay()
    #expect(try state.shouldSubmit(envelope))
}

@Test func metadataRoundTripPreservesOriginalManifestAndRejectsMismatchedIdentity() throws {
    let envelope = try linkEnvelope()
    let metadata = LinkWireFormat.fileMetadata(envelope)
    #expect(try LinkWireFormat.fileEnvelope(metadata) == envelope)
    var changed = metadata
    changed["chunk_id"] = "../../private"
    #expect(throws: LinkError.invalidMetadata) { try LinkWireFormat.fileEnvelope(changed) }
    changed["chunk_id"] = UUID().uuidString
    #expect(throws: LinkError.invalidMetadata) { try LinkWireFormat.fileEnvelope(changed) }
    #expect(throws: LinkError.controlMessageTooLarge) {
        try LinkWireFormat.controlMessage(["protocol_version": 1, "control": Data(repeating: 0, count: 16_385)])
    }
}

@Test func outstandingTransferReconciliationPreventsDuplicateSubmission() throws {
    let envelope = try linkEnvelope()
    var state = LinkSubmissionState()
    state.update(activation: .activated, isReachable: true)
    try state.reconcile([envelope])
    #expect(try !state.shouldSubmit(envelope))
    try state.reconcile([])
    #expect(try !state.shouldSubmit(envelope))
    state.allowFileReplay()
    #expect(try state.shouldSubmit(envelope))
}

@Test func outstandingFileBudgetIncludesTransfersRecoveredFromTheSystemQueue() throws {
    let limit = LinkSubmissionState.maximumOutstandingFiles
    let envelopes = try (0..<(limit + 1)).map { _ in try linkEnvelope() }
    var state = LinkSubmissionState()
    state.update(activation: .activated, isReachable: false)
    try state.reconcile(Array(envelopes.prefix(limit)))
    let full = try state.shouldSubmit(envelopes[limit])
    #expect(!full)
    state.didFinish(chunkID: envelopes[0].manifest.chunkID)
    let admitted = try state.shouldSubmit(envelopes[limit])
    #expect(admitted)
    let overLimit = try state.shouldSubmit(linkEnvelope())
    #expect(!overLimit)
    try state.reconcile(Array(repeating: envelopes[0], count: limit))
    let legacyDuplicateQueue = try state.shouldSubmit(envelopes[limit])
    #expect(!legacyDuplicateQueue)
    state.didFinish(chunkID: envelopes[0].manifest.chunkID)
    let stillOutstanding = try state.shouldSubmit(envelopes[0])
    #expect(!stillOutstanding)
    let freedSlot = try state.shouldSubmit(linkEnvelope())
    #expect(freedSlot)

    let bulkLimit = LinkSubmissionState.bulkMaximumOutstandingFiles
    #expect(bulkLimit == 6)
    var bulkState = LinkSubmissionState(maximumOutstandingFiles: bulkLimit)
    bulkState.update(activation: .activated, isReachable: false)
    for _ in 0..<bulkLimit {
        #expect(try bulkState.shouldSubmit(linkEnvelope()))
    }
    #expect(try !bulkState.shouldSubmit(linkEnvelope()))
}

@Test func controlQueueEnforcesCountAndEncodedByteBudgetAndRetriesOnlyFailedMessages() throws {
    let messages: [ControlMessage] = (0..<40).map { _ in .deleteApplied(DeleteApplied(deletionID: UUID(), deviceID: UUID())) }
    var state = LinkControlSubmissionState()
    var accepted: [ControlMessage] = []
    for message in messages {
        let result = try state.reserve(message)
        if case .submitted = result { accepted.append(message) }
    }
    #expect(accepted.count == 32)
    #expect(try accepted.reduce(0) { try $0 + WireJSON.encode($1).count } <= LinkWireFormat.maximumControlBytes)
    try state.didFinish(messages[0], failed: false)
    let completed = try state.reserve(messages[0])
    #expect(completed == .alreadySubmitted)
    let next = try state.reserve(messages[32])
    #expect(next == .submitted)
    try state.didFinish(messages[1], failed: true, now: 100)
    #expect(try state.reserve(messages[1], now: 129) == .retryLater)
    let retry = try state.reserve(messages[1], now: 130)
    #expect(retry == .submitted)
    state.allowReplay()
    let duplicate = try state.reserve(messages[1])
    #expect(duplicate == .alreadySubmitted)
    try state.reconcile([])
    let replay = try state.reserve(messages[0])
    #expect(replay == .submitted)
    state.allowReplay()
    try state.reconcile(Array(repeating: messages[0], count: 32))
    let legacyQueue = try state.reserve(messages[39])
    #expect(legacyQueue == .deferred)
}

@Test func failedControlBacksOffWithoutBlockingHealthyMessagesAndReplayCannotBypassIt() throws {
    let failed = ControlMessage.deleteApplied(DeleteApplied(deletionID: UUID(), deviceID: UUID()))
    let healthy = ControlMessage.deleteApplied(DeleteApplied(deletionID: UUID(), deviceID: UUID()))
    var state = LinkControlSubmissionState()
    #expect(try state.reserve(failed, now: 100) == .submitted)
    try state.didFinish(failed, failed: true, now: 100)
    #expect(state.hasRetryableControls)
    state.allowReplay()
    #expect(try state.reserve(failed, now: 129) == .retryLater)
    #expect(try state.reserve(healthy, now: 101) == .submitted)
    #expect(try state.reserve(failed, now: 130) == .submitted)
    try state.didFinish(failed, failed: true, now: 130)
    try state.allowReplay(failed)
    #expect(try state.reserve(failed, now: 189) == .retryLater)
    #expect(try state.reserve(failed, now: 190) == .submitted)
    try state.didFinish(failed, failed: false, now: 191)
    #expect(!state.hasRetryableControls)
    #expect(try state.reserve(failed, now: 500) == .alreadySubmitted)
    #expect(try state.reserve(healthy, now: 500) == .alreadySubmitted)
}

@Test func controlBatchStopsAtBytesBeforeThirtyTwoReceipts() throws {
    let m = try linkEnvelope().manifest
    var state = LinkControlSubmissionState()
    var batch = LinkControlBudget()
    var bytes = 0, count = 0
    for _ in 0..<40 {
        let receipt = try Receipt(receiverDeviceID: UUID(), libraryInstanceID: UUID(), chunkID: m.chunkID,
                                  audioSHA256: m.audioSHA256, manifestSHA256: String(repeating: "a", count: 64))
        let message = ControlMessage.receiptApplied(ReceiptApplied(receipt: receipt))
        let included = try batch.include(message)
        let submitted = try state.reserve(message)
        if included {
            #expect(submitted == .submitted)
            bytes += try WireJSON.encode(message).count; count += 1
        } else { #expect(submitted == .deferred) }
    }
    #expect(count > 0 && count < 32)
    #expect(bytes <= LinkWireFormat.maximumControlBytes)
}

@Test func failedActivationFinishesCurrentGrantWithoutWaitingForFutureConnectivity() {
    #expect(LinkBackgroundDrain.result(activation: .failed, hasPendingContent: true, processing: false) == .failed)
    #expect(LinkBackgroundDrain.result(activation: .inactive, hasPendingContent: false, processing: false) == .failed)
    #expect(LinkBackgroundDrain.result(activation: .activating, hasPendingContent: false, processing: false) == .pending)
    #expect(LinkBackgroundDrain.result(activation: .activated, hasPendingContent: true, processing: false) == .pending)
    #expect(LinkBackgroundDrain.result(activation: .activated, hasPendingContent: false, processing: true) == .pending)
    #expect(LinkBackgroundDrain.result(activation: .activated, hasPendingContent: false, processing: false) == .completed)
}

@Test @MainActor func expirationAndDrainCleanupCompleteEachGrantOnceWithoutTouchingANewGrant() {
    let registry = LinkRefreshTasks<UUID>()
    let first = UUID(), second = UUID(), next = UUID()
    var firstCount = 0, secondCount = 0, nextCount = 0
    registry.insert(first) {
        firstCount += 1
        registry.completeAll()
    }
    registry.insert(second) { secondCount += 1 }
    registry.completeAll()
    registry.complete(first)
    registry.complete(second)
    #expect(firstCount == 1 && secondCount == 1 && registry.isEmpty)
    registry.insert(next) { nextCount += 1 }
    // An expiration already queued for the old task must not cancel the next OS grant.
    if registry.contains(first) { registry.completeAll() }
    #expect(nextCount == 0 && registry.contains(next))
    registry.completeAll()
    registry.completeAll()
    #expect(nextCount == 1 && registry.isEmpty)
}

@Test func scanFileBatchAdvancesPastUnacknowledgedHeadRetriesWithoutStarvingNewChunks() async throws {
    struct Item {
        let sequence: Int64
        let envelope: ManifestEnvelope
    }
    let items = try (1...48).map { Item(sequence: Int64($0), envelope: try linkEnvelope()) }
    var state = LinkSubmissionState()
    state.update(activation: .activated, isReachable: false)
    var now: TimeInterval = 100
    var cursor: Int64 = 0

    // Upload the first 32 chunks without receipts (e.g. companion update staged on iPhone).
    for _ in 0..<8 {
        let outcome = try #require(await scanFileBatch(
            after: cursor, maximumScanned: 32,
            hasDueRetries: { state.hasDueFileRetries(now: now) },
            sequenceOf: \.sequence,
            loadPage: { after in Array(items.filter { $0.sequence > after }.prefix(4)) },
            submit: { item in try state.reserve(item.envelope, now: now) }
        ))
        cursor = outcome.cursor
        for item in items where state.hasRetryableFiles == false || item.sequence <= cursor {
            _ = state.didFinish(chunkID: item.envelope.manifest.chunkID, now: now)
        }
        now += 1
    }
    #expect(cursor == 32)
    // Advance past the 900s receipt wait so chunks 1..32 constantly report due retries.
    now = 1_100
    #expect(state.hasDueFileRetries(now: now))

    var newlySubmitted: [Int64] = []
    for _ in 0..<4 {
        var batchSubmitted: [Item] = []
        let outcome = try #require(await scanFileBatch(
            after: cursor, maximumScanned: 32,
            hasDueRetries: { state.hasDueFileRetries(now: now) },
            sequenceOf: \.sequence,
            loadPage: { after in Array(items.filter { $0.sequence > after }.prefix(4)) },
            submit: { item in
                let result = try state.reserve(item.envelope, now: now)
                if result == .submitted { batchSubmitted.append(item) }
                return result
            }
        ))
        cursor = outcome.cursor
        newlySubmitted.append(contentsOf: batchSubmitted.map(\.sequence))
        for item in batchSubmitted {
            state.didFinish(chunkID: item.envelope.manifest.chunkID, now: now)
        }
    }
    #expect(newlySubmitted == Array(33...48))

    // Once the tail (48) has been reached, the next pass wraps around to 0 to service due retries.
    var wrappedSubmitted: [Int64] = []
    let wrappedOutcome = try #require(await scanFileBatch(
        after: cursor, maximumScanned: 32,
        hasDueRetries: { state.hasDueFileRetries(now: now) },
        sequenceOf: \.sequence,
        loadPage: { after in Array(items.filter { $0.sequence > after }.prefix(4)) },
        submit: { item in
            let result = try state.reserve(item.envelope, now: now)
            if result == .submitted { wrappedSubmitted.append(item.sequence) }
            return result
        }
    ))
    #expect(wrappedOutcome.wrapped)
    #expect(wrappedSubmitted == [1, 2, 3, 4])
}

@Test func controlReplyMetadataRoundTripsAndPreservesBackwardCompatibility() throws {
    let ackOnly = try LinkWireFormat.controlReplyMetadata(preserved: true)
    #expect(ackOnly["control_preserved"] as? Bool == true)
    #expect(try LinkWireFormat.controlReplyMessage(ackOnly) == nil)

    let identity = ControlMessage.receiverIdentity(ReceiverIdentity(
        messageID: UUID(), receiverDeviceID: UUID(), libraryInstanceID: UUID()))
    let withReply = try LinkWireFormat.controlReplyMetadata(preserved: true, reply: identity)
    #expect(withReply["control_preserved"] as? Bool == true)
    #expect(try LinkWireFormat.controlReplyMessage(withReply) == identity)

    let rejected = try LinkWireFormat.controlReplyMetadata(preserved: false, reply: identity)
    #expect(rejected["control_preserved"] as? Bool == false)
    #expect(try LinkWireFormat.controlReplyMessage(rejected) == nil)

    // AudioBlock receiverMismatch reply embeds LinkWireFormat.controlMetadata without control_preserved.
    var blockMismatchReply = try LinkWireFormat.controlMetadata(identity)
    blockMismatchReply["audio_block_rejected"] = true
    #expect(try LinkWireFormat.controlReplyMessage(blockMismatchReply) == identity)
    #expect(AudioBlockTransferError.receiverMismatch != AudioBlockTransferError.rejected)

    // SelectedWatchContext.canExchangeLiveStatus distinguishes live interactive status from background availability.
    let clock = SelectedWatchEventClock()
    let staged = clock.select(activation: .activated, peerState: .companionNotInstalled, directoryURL: nil)
    #expect(!staged.isAvailable && staged.canExchangeLiveStatus)
    let unpaired = clock.select(activation: .activated, peerState: .notPaired, directoryURL: nil)
    #expect(!unpaired.canExchangeLiveStatus)

    // ControlMessage.targetedReceiverIdentity uniformly extracts receiver-bound Watch controls.
    let dev = UUID(), lib = UUID()
    let env = try linkEnvelope()
    let rec = try Receipt(receiverDeviceID: dev, libraryInstanceID: lib, chunkID: env.manifest.chunkID,
                          audioSHA256: env.manifest.audioSHA256, manifestSHA256: env.manifestSHA256)
    let applied = ControlMessage.receiptApplied(ReceiptApplied(receipt: rec))
    #expect(applied.targetedReceiverIdentity?.deviceID == dev && applied.targetedReceiverIdentity?.libraryInstanceID == lib)
    let req = ControlMessage.reconcileRequest(try ReconcileRequest(sourceDeviceID: UUID(), receiverDeviceID: dev, libraryInstanceID: lib,
                                                                    items: [ReconcileChunkIdentity(envelope: env)]))
    #expect(req.targetedReceiverIdentity?.deviceID == dev && req.targetedReceiverIdentity?.libraryInstanceID == lib)
    let mark = ControlMessage.captureMark(try CaptureMark(sessionID: UUID(), epochID: UUID(), sourceDeviceID: UUID(), sourceFrame: 16))
    #expect(mark.targetedReceiverIdentity == nil)
}

@Test func precheckReservationAndSubmittedLookupMatchReserveAcrossLargeBacklog() async throws {
    let items = try (1...420).map { (sequence: Int64($0), envelope: try linkEnvelope()) }
    var state = LinkSubmissionState()
    state.update(activation: .activated, isReachable: false)
    let now: TimeInterval = 100

    // Simulate 380 chunks already uploaded via transferFile and awaiting durable receipts.
    for index in 0..<380 {
        let envelope = items[index].envelope
        #expect(!state.hasSubmittedFileTransfer(chunkID: envelope.manifest.chunkID))
        #expect(try state.precheckReservation(envelope, now: now) == nil)
        #expect(try state.reserve(envelope, now: now) == .submitted)
        #expect(state.hasSubmittedFileTransfer(chunkID: envelope.manifest.chunkID))
        #expect(try state.precheckReservation(envelope, now: now) == .alreadySubmitted)
        _ = state.didFinish(chunkID: envelope.manifest.chunkID, now: now)
        #expect(state.hasSubmittedFileTransfer(chunkID: envelope.manifest.chunkID))
        #expect(try state.precheckReservation(envelope, now: now) == .alreadySubmitted)
    }

    // Even from cursor 0, a single 512-row scan skips all 380 awaiting-receipt rows in memory and fills 4 slots.
    var submittedSequences: [Int64] = []
    let outcome = try #require(await scanFileBatch(
        after: 0, maximumScanned: 512,
        hasDueRetries: { state.hasDueFileRetries(now: now) },
        sequenceOf: \.sequence,
        loadPage: { after in Array(items.filter { $0.sequence > after }.prefix(4)) },
        submit: { item in
            if let blocked = try state.precheckReservation(item.envelope, now: now) { return blocked }
            let result = try state.reserve(item.envelope, now: now)
            if result == .submitted { submittedSequences.append(item.sequence) }
            return result
        }
    ))
    #expect(submittedSequences == [381, 382, 383, 384])
    #expect(outcome.cursor == 384)
    #expect(outcome.deferred)
    #expect(try state.precheckReservation(items[384].envelope, now: now) == .deferred)
}

@Test func brokenFileChannelBacksOffWholeChannelInsteadOfFailingEntireBacklog() throws {
    let backlog = try (0..<200).map { _ in try linkEnvelope() }
    var state = LinkSubmissionState(maximumOutstandingFiles: LinkSubmissionState.bulkMaximumOutstandingFiles)
    state.update(activation: .activated, isReachable: false)

    #expect(try state.reserve(backlog[0], now: 10) == .submitted)
    let firstFailed = state.didFinish(chunkID: backlog[0].manifest.chunkID, failed: true, channelFailure: true, now: 11)
    #expect(firstFailed)
    #expect(state.isRecoveringChannel)
    #expect(state.isChannelCoolingDown(now: 40))

    // During cooldown, none of the remaining 199 chunks may enter WCSession.transferFile.
    for item in backlog.dropFirst() {
        #expect(try state.reserve(item, now: 40) == .deferred)
    }
    #expect(state.nextRetryDelay(now: 25) == 16)

    // At cooldown expiry (t=41), exactly one half-open probe is admitted.
    #expect(!state.isChannelCoolingDown(now: 41))
    #expect(try state.reserve(backlog[1], now: 41) == .submitted)
    #expect(state.isChannelCoolingDown(now: 41))
    #expect(try state.reserve(backlog[2], now: 41) == .deferred)

    // Probe succeeds -> full concurrency reopens immediately.
    let probeFailed = state.didFinish(chunkID: backlog[1].manifest.chunkID, failed: false, channelFailure: false, now: 42)
    #expect(!probeFailed)
    #expect(!state.isRecoveringChannel)
    #expect(state.isAwaitingReceipt(chunkID: backlog[1].manifest.chunkID))
    for index in 2..<8 {
        #expect(try state.reserve(backlog[index], now: 42) == .submitted)
    }
}

@Test func scanPrioritizedFileBatchPrefersSpeechAndInterleavesTwoNewestOneOldest() async throws {
    struct Entry { let sequence: Int64; let priority: Int }
    // 40 overnight silent chunks (1..40) + 6 fresh morning speech chunks (41..46).
    let silentEntries = (1...40).map { Entry(sequence: Int64($0), priority: 1) }
    let speechEntries = (41...46).map { Entry(sequence: Int64($0), priority: 0) }

    func loader(priority: Int, newestFirst: Bool, boundary: Int64?, pageSize: Int) -> [Entry] {
        let source = priority == 0 ? speechEntries : silentEntries
        if newestFirst {
            let filtered = source.filter { boundary == nil || $0.sequence < boundary! }.reversed()
            return Array(filtered.prefix(pageSize))
        } else {
            let filtered = source.filter { $0.sequence > (boundary ?? 0) }
            return Array(filtered.prefix(pageSize))
        }
    }

    // 1. With a 4-slot transport cap, only speech chunks are submitted (in 2-newest : 1-oldest order)
    //    and silent chunks are NEVER scanned or submitted!
    var submittedBounded: [Int64] = []
    var loadedPriorities: [Int] = []
    let bounded = try #require(await scanPrioritizedFileBatch(
        maximumScanned: 64,
        pageSize: 4,
        sequenceOf: \.sequence,
        loadPage: { priority, newestFirst, boundary in
            loadedPriorities.append(priority)
            return loader(priority: priority, newestFirst: newestFirst, boundary: boundary, pageSize: 4)
        },
        submit: { entry in
            if submittedBounded.count >= 4 { return .deferred }
            submittedBounded.append(entry.sequence)
            return .submitted
        }
    ))
    #expect(bounded.deferred)
    #expect(submittedBounded == [46, 45, 41, 44], "Must send 2 newest speech : 1 oldest speech first")
    #expect(!loadedPriorities.contains(1), "Must not touch silent tier while speech fills transport slots")

    // 2. With ample capacity, all 6 speech chunks drain in exact 2:1 order BEFORE any silent chunk,
    //    and no sequence is ever submitted twice.
    var submittedAll: [Int64] = []
    let full = try #require(await scanPrioritizedFileBatch(
        maximumScanned: 128,
        pageSize: 4,
        sequenceOf: \.sequence,
        loadPage: { priority, newestFirst, boundary in
            loader(priority: priority, newestFirst: newestFirst, boundary: boundary, pageSize: 4)
        },
        submit: { entry in
            submittedAll.append(entry.sequence)
            return .submitted
        }
    ))
    #expect(!full.deferred)
    #expect(submittedAll.count == 46)
    #expect(Set(submittedAll).count == 46)
    #expect(Array(submittedAll.prefix(6)) == [46, 45, 41, 44, 43, 42])
    #expect(Array(submittedAll.dropFirst(6).prefix(6)) == [40, 39, 1, 38, 37, 2])

    // 3. Mixed alreadySubmitted/retryLater + submissionsSinceOldest == 2:
    //    when oldest head (41) is alreadySubmitted, immediately yields to newest (46 skipped -> 45 submitted)
    //    so awaiting-receipt oldest chunks can NEVER starve fresh live speech!
    var mixedSubmitted: [Int64] = []
    let skippedSet: Set<Int64> = [41, 46]
    let mixed = try #require(await scanPrioritizedFileBatch(
        cursor: PrioritizedFileScanCursor(submissionsSinceOldest: 2),
        maximumScanned: 16,
        pageSize: 4,
        sequenceOf: \.sequence,
        loadPage: { priority, newestFirst, boundary in
            loader(priority: priority, newestFirst: newestFirst, boundary: boundary, pageSize: 4)
        },
        submit: { entry in
            if entry.priority == 1 { return .deferred }
            if skippedSet.contains(entry.sequence) { return .alreadySubmitted }
            mixedSubmitted.append(entry.sequence)
            return .submitted
        }
    ))
    #expect(mixed.deferred)
    #expect(mixedSubmitted == [45, 42, 44, 43], "Skipped oldest (41) must yield to newest (45), then resume oldest (42)")

    // 4. P0 regression (connectivityGrant starvation): submissionsSinceOldest == 2 with 40 awaiting-receipt
    //    oldest speech chunks + 1 fresh newest speech chunk under maximumScanned == 32 MUST submit fresh speech immediately!
    let heavySpeech = (1...41).map { Entry(sequence: Int64($0), priority: 0) }
    func heavyLoader(priority: Int, newestFirst: Bool, boundary: Int64?, pageSize: Int) -> [Entry] {
        guard priority == 0 else { return [] }
        if newestFirst {
            return Array(heavySpeech.filter { boundary == nil || $0.sequence < boundary! }.reversed().prefix(pageSize))
        }
        return Array(heavySpeech.filter { $0.sequence > (boundary ?? 0) }.prefix(pageSize))
    }
    var liveSubmitted: [Int64] = []
    let grantOutcome = try #require(await scanPrioritizedFileBatch(
        cursor: PrioritizedFileScanCursor(submissionsSinceOldest: 2),
        maximumScanned: 32,
        pageSize: 16,
        sequenceOf: \.sequence,
        loadPage: { p, n, b in heavyLoader(priority: p, newestFirst: n, boundary: b, pageSize: 16) },
        submit: { entry in
            if entry.sequence <= 40 { return .alreadySubmitted }
            liveSubmitted.append(entry.sequence)
            return .submitted
        }
    ))
    #expect(liveSubmitted == [41], "Fresh live speech at newest tip must submit immediately even behind 40 awaiting-receipt oldest chunks")
    #expect(grantOutcome.submittedAny)

    // 5. P0 regression (resumable cursor across grants): when the newest 32 chunks (10..41) are alreadySubmitted
    //    under maximumScanned == 32, Pass 1 persists progress without livelocking and Pass 2 resumes at chunk 9!
    var pass1Submitted: [Int64] = []
    let pass1 = try #require(await scanPrioritizedFileBatch(
        maximumScanned: 32,
        pageSize: 16,
        sequenceOf: \.sequence,
        loadPage: { p, n, b in heavyLoader(priority: p, newestFirst: n, boundary: b, pageSize: 16) },
        submit: { entry in
            if entry.sequence >= 10 { return .alreadySubmitted }
            pass1Submitted.append(entry.sequence)
            return .submitted
        }
    ))
    #expect(pass1.scanned == 32 && !pass1.submittedAny && !pass1.deferred)
    #expect(pass1.cursor.newestByPriority[0] == 10)
    var pass2Submitted: [Int64] = []
    let pass2 = try #require(await scanPrioritizedFileBatch(
        cursor: pass1.cursor,
        maximumScanned: 32,
        pageSize: 16,
        sequenceOf: \.sequence,
        loadPage: { p, n, b in heavyLoader(priority: p, newestFirst: n, boundary: b, pageSize: 16) },
        submit: { entry in
            if entry.sequence >= 10 { return .alreadySubmitted }
            pass2Submitted.append(entry.sequence)
            return .submitted
        }
    ))
    #expect(pass2Submitted.first == 9, "Pass 2 must resume right below persisted cursor (10) instead of rescanning tip")
    #expect(Set(pass2Submitted) == Set(1...9))
    #expect(pass2.cursor.newestByPriority.isEmpty, "Completed full sweep clears saved cursors")

    // 6. P1 regression: a backed-off priority-0 speech chunk whose cursor crossed while priority-1 silent
    //    backlog drained (hitting .deferred) MUST immediately preempt priority-1 when its retry matures,
    //    while a due priority-1 retry behind >maximumScanned awaiting-receipt priority-0 chunks must NOT livelock.
    let overnightBacklog = (1...40).map { Entry(sequence: Int64($0), priority: 1) } + [Entry(sequence: 401, priority: 0)]
    func overnightLoader(priority: Int, newestFirst: Bool, boundary: Int64?, pageSize: Int) -> [Entry] {
        let tier = overnightBacklog.filter { $0.priority == priority }
        if newestFirst {
            return Array(tier.filter { boundary == nil || $0.sequence < boundary! }.reversed().prefix(pageSize))
        }
        return Array(tier.filter { $0.sequence > (boundary ?? 0) }.prefix(pageSize))
    }
    var speechMatured = false
    var retryCursor = PrioritizedFileScanCursor()
    for _ in 0..<2 {
        var slotsUsed = 0
        let grant = try #require(await scanPrioritizedFileBatch(
            cursor: retryCursor, maximumScanned: 32, pageSize: 16,
            hasDueRetries: { speechMatured },
            sequenceOf: \.sequence,
            loadPage: { p, n, b in overnightLoader(priority: p, newestFirst: n, boundary: b, pageSize: 16) },
            submit: { entry in
                if entry.sequence == 401 && !speechMatured { return .retryLater }
                if slotsUsed >= 4 { return .deferred }
                slotsUsed += 1
                return .submitted
            }
        ))
        #expect(grant.deferred)
        retryCursor = grant.cursor
    }
    // After 2 grants, priority-0 newest & oldest cursors both sit on 401 (crossed).
    #expect(retryCursor.newestByPriority[0] == 401 && retryCursor.oldestByPriority[0] == 401)
    #expect(!retryCursor.hadDueRetries)
    speechMatured = true
    var grant3Submitted: [Int64] = []
    let grant3 = try #require(await scanPrioritizedFileBatch(
        cursor: retryCursor, maximumScanned: 32, pageSize: 16,
        hasDueRetries: { speechMatured },
        sequenceOf: \.sequence,
        loadPage: { p, n, b in overnightLoader(priority: p, newestFirst: n, boundary: b, pageSize: 16) },
        submit: { entry in
            if grant3Submitted.count >= 4 { return .deferred }
            grant3Submitted.append(entry.sequence)
            if entry.sequence == 401 { speechMatured = false }
            return .submitted
        }
    ))
    #expect(grant3Submitted.first == 401, "Matured speech retry must preempt remaining overnight silent backlog")
    #expect(!grant3.cursor.hadDueRetries, "Cleared retry state allows subsequent maturing retries to trigger rising edge")

    // Twin anti-livelock check: due priority-1 retry behind 40 awaiting-receipt priority-0 chunks
    // clears positions once on rising edge, then preserves progress across grants to reach priority-1.
    let speechWallPlusSilent = (1...40).map { Entry(sequence: Int64($0), priority: 0) } + [Entry(sequence: 500, priority: 1)]
    func wallLoader(priority: Int, newestFirst: Bool, boundary: Int64?, pageSize: Int) -> [Entry] {
        let tier = speechWallPlusSilent.filter { $0.priority == priority }
        if newestFirst {
            return Array(tier.filter { boundary == nil || $0.sequence < boundary! }.reversed().prefix(pageSize))
        }
        return Array(tier.filter { $0.sequence > (boundary ?? 0) }.prefix(pageSize))
    }
    var silentRetryDue = true
    let wallGrant1 = try #require(await scanPrioritizedFileBatch(
        cursor: PrioritizedFileScanCursor(newestByPriority: [0: 25]),
        maximumScanned: 32, pageSize: 16,
        hasDueRetries: { silentRetryDue },
        sequenceOf: \.sequence,
        loadPage: { p, n, b in wallLoader(priority: p, newestFirst: n, boundary: b, pageSize: 16) },
        submit: { entry in entry.priority == 0 ? .alreadySubmitted : .submitted }
    ))
    #expect(wallGrant1.scanned == 32 && !wallGrant1.submittedAny && wallGrant1.cursor.hadDueRetries)
    var wallGrant2Submitted: [Int64] = []
    let wallGrant2 = try #require(await scanPrioritizedFileBatch(
        cursor: wallGrant1.cursor,
        maximumScanned: 32, pageSize: 16,
        hasDueRetries: { silentRetryDue },
        sequenceOf: \.sequence,
        loadPage: { p, n, b in wallLoader(priority: p, newestFirst: n, boundary: b, pageSize: 16) },
        submit: { entry in
            if entry.priority == 0 { return .alreadySubmitted }
            wallGrant2Submitted.append(entry.sequence)
            silentRetryDue = false
            return .submitted
        }
    ))
    #expect(wallGrant2Submitted == [500], "Grant 2 must resume past the 32 scanned speech chunks and submit due priority-1 retry")
    #expect(!wallGrant2.cursor.hadDueRetries)

    // 7. Grant cancellation (`loadPage` or `submit` returning nil) aborts immediately with nil.
    let cancelledOnLoad = try await scanPrioritizedFileBatch(
        maximumScanned: 16, pageSize: 4, sequenceOf: \.sequence,
        loadPage: { _, _, _ -> [Entry]? in nil },
        submit: { _ in .submitted }
    )
    #expect(cancelledOnLoad == nil)
    let cancelledOnSubmit = try await scanPrioritizedFileBatch(
        maximumScanned: 16, pageSize: 4, sequenceOf: \.sequence,
        loadPage: { priority, newestFirst, boundary in
            loader(priority: priority, newestFirst: newestFirst, boundary: boundary, pageSize: 4)
        },
        submit: { _ -> FileSubmissionResult? in nil }
    )
    #expect(cancelledOnSubmit == nil)
}

import Foundation
import Testing
import MoMoContracts
@testable import MoMoLink

struct FileAttemptLedgerTests {
    @Test func SDKSnapshotAdoptsADifferentRealAttemptWhenTheJournalAttemptHasExited() throws {
        let file = try envelope(), start = Date(timeIntervalSince1970: 1_000), actualID = UUID()
        var journal = FileAttemptLedger()
        let absentID = try journal.begin(file, now: start)
        journal.finish(chunkID: file.manifest.chunkID, attemptID: absentID)
        let now = start.addingTimeInterval(1_000)
        try journal.reconcileSnapshot([FileTransferObservation(envelope: file, attemptID: actualID, completedUnits: 3)], now: now)
        let actual = try #require(journal.attempts[file.manifest.chunkID])
        #expect(actual.outstanding && actual.attemptID == actualID)
        #expect(actual.startedAt == now && actual.lastProgressAt == now && actual.completedUnits == 3)
        #expect(!journal.hasStalledOutstanding(olderThan: FileAttemptLedger.lease, now: now))
        #expect(journal.hasStalledOutstanding(olderThan: FileAttemptLedger.lease, now: now.addingTimeInterval(901)))
        #expect(!journal.acceptsFileCallback(chunkID: file.manifest.chunkID, attemptID: absentID))
        #expect(journal.acceptsFileCallback(chunkID: file.manifest.chunkID, attemptID: actualID))
    }

    @Test func duplicateSDKCopiesKeepTheCurrentAttemptAcrossSnapshotOrderChanges() throws {
        let file = try envelope(), start = Date(timeIntervalSince1970: 1_000)
        var journal = FileAttemptLedger()
        let current = try journal.begin(file, now: start), other = UUID()
        for second in [100.0, 300, 901] {
            let oldCopy = FileTransferObservation(envelope: file, attemptID: other, completedUnits: Int64(second))
            let selected = FileTransferObservation(envelope: file, attemptID: current, completedUnits: 0)
            let snapshot = second == 300 ? [selected, oldCopy] : [oldCopy, selected]
            try journal.reconcileSnapshot(snapshot, now: start.addingTimeInterval(second))
            #expect(journal.attempts[file.manifest.chunkID]?.attemptID == current)
        }
        #expect(journal.hasStalledOutstanding(olderThan: FileAttemptLedger.lease, now: start.addingTimeInterval(901)))
        #expect(!journal.acceptsFileCallback(chunkID: file.manifest.chunkID, attemptID: other))
    }

    @Test func aJournalWriteBeforeTheSDKCallCannotInventAnOutstandingSDKCopyAfterRestart() throws {
        let file = try envelope(), now = Date(timeIntervalSince1970: 1_000)
        var journal = FileAttemptLedger()
        let unsubmitted = try journal.begin(file, now: now)
        journal = try JSONDecoder().decode(FileAttemptLedger.self, from: JSONEncoder().encode(journal))
        try journal.reconcileSnapshot([], now: now.addingTimeInterval(1))
        #expect(journal.attempts[file.manifest.chunkID]?.outstanding == false)
        #expect(try journal.canAdmit(file, now: now.addingTimeInterval(1)))
        let fresh = try journal.begin(file, now: now.addingTimeInterval(1))
        #expect(fresh != unsubmitted)
        #expect(!journal.acceptsFileCallback(chunkID: file.manifest.chunkID, attemptID: unsubmitted))
    }

    @Test func singleStallLeaseDetectsZeroProgressAndConfirmedReceiptRetiresStalledSlot() throws {
        let first = try envelope(), second = try envelope(), start = Date(timeIntervalSince1970: 1_000)
        var journal = FileAttemptLedger()
        let firstID = try journal.begin(first, now: start)
        let secondID = try journal.begin(second, now: start.addingTimeInterval(5))
        #expect(!journal.hasStalledOutstanding(olderThan: FileAttemptLedger.lease, now: start.addingTimeInterval(FileAttemptLedger.lease - 1)))
        #expect(journal.hasStalledOutstanding(olderThan: FileAttemptLedger.lease, now: start.addingTimeInterval(FileAttemptLedger.lease)))

        // Actual byte progress on any slot keeps the queue healthy.
        try journal.observe(envelope: second, attemptID: secondID, completedUnits: 512, now: start.addingTimeInterval(FileAttemptLedger.lease))
        #expect(!journal.hasStalledOutstanding(olderThan: FileAttemptLedger.lease, now: start.addingTimeInterval(FileAttemptLedger.lease + 60)))

        // Direct AudioBlock/LocalSync confirmation removes the stalled attempt cleanly without waiting for cancel cooldown.
        journal.confirm(chunkID: first.manifest.chunkID)
        #expect(journal.attempts[first.manifest.chunkID] == nil)
        #expect(!journal.acceptsFileCallback(chunkID: first.manifest.chunkID, attemptID: firstID))
    }

    @Test func legacyAdoptionAndRepeatedReachabilityDoNotRenewThePersistedLease() throws {
        let envelope = try envelope(), start = Date(timeIntervalSince1970: 1_000)
        var journal = FileAttemptLedger()
        try journal.observe(envelope: envelope, attemptID: nil, completedUnits: 0, now: start)
        for second in [100.0, 300, 899] {
            try journal.observe(envelope: envelope, attemptID: nil, completedUnits: 0, now: start.addingTimeInterval(second))
        }
        journal = try JSONDecoder().decode(FileAttemptLedger.self, from: JSONEncoder().encode(journal))
        #expect(!journal.hasStalledOutstanding(olderThan: FileAttemptLedger.lease, now: start.addingTimeInterval(899)))
        #expect(journal.hasStalledOutstanding(olderThan: FileAttemptLedger.lease, now: start.addingTimeInterval(901)))
        #expect(journal.attempts[envelope.manifest.chunkID]?.lastProgressAt == start)
    }

    @Test func legacyPersistedCancellationFieldsAndSixSlotUpgradeQueueRemainBackwardCompatible() throws {
        let start = Date(timeIntervalSince1970: 10_000)
        let cancelling = try envelope()
        let zombies = try (0..<6).map { _ in try envelope() }
        let cancellingAttemptID = UUID()
        let cancelledAt = start.addingTimeInterval(901)
        let retryNotBefore = cancelledAt.addingTimeInterval(300)

        var legacyAttempts: [UUID: FileTransferAttempt] = [
            cancelling.manifest.chunkID: FileTransferAttempt(
                chunkID: cancelling.manifest.chunkID,
                manifestSHA256: cancelling.manifestSHA256,
                attemptID: cancellingAttemptID,
                startedAt: start,
                lastProgressAt: start,
                completedUnits: 0,
                outstanding: true,
                cancellationRequestedAt: cancelledAt,
                retryNotBefore: retryNotBefore
            )
        ]
        for zombie in zombies {
            legacyAttempts[zombie.manifest.chunkID] = FileTransferAttempt(
                chunkID: zombie.manifest.chunkID,
                manifestSHA256: zombie.manifestSHA256,
                attemptID: UUID(),
                startedAt: start,
                lastProgressAt: start,
                completedUnits: 0,
                outstanding: true
            )
        }
        struct LegacyPayload: Encodable {
            let controlGeneration = UUID()
            let acceptsLegacyControlCallbacks = true
            let controlScopeID: UUID? = nil
            let attempts: [UUID: FileTransferAttempt]
        }
        let encoded = try JSONEncoder().encode(LegacyPayload(attempts: legacyAttempts))
        var journal = try JSONDecoder().decode(FileAttemptLedger.self, from: encoded)

        // Persisted cancellation entry rejects late callbacks and blocks re-admission until SDK exit + retryNotBefore.
        #expect(!journal.acceptsFileCallback(chunkID: cancelling.manifest.chunkID, attemptID: cancellingAttemptID))
        #expect(try !journal.canAdmit(cancelling, now: retryNotBefore.addingTimeInterval(600)))

        // All 6 legacy zombie slots are tracked and detected as stalled; confirming them clears every slot cleanly.
        #expect(journal.hasStalledOutstanding(olderThan: FileAttemptLedger.lease, now: cancelledAt))
        for zombie in zombies {
            #expect(try journal.allowsInteractiveAudioBlock(for: zombie))
            journal.confirm(chunkID: zombie.manifest.chunkID)
        }
        // Only the pre-existing cancelling entry remains, so hasStalledOutstanding is false.
        #expect(!journal.hasStalledOutstanding(olderThan: FileAttemptLedger.lease, now: cancelledAt))

        // Once SDK drops the cancelling copy, cooldown still holds until retryNotBefore, then clears cleanly.
        journal.reconcileOutstanding([], now: cancelledAt)
        #expect(try !journal.canAdmit(cancelling, now: retryNotBefore.addingTimeInterval(-1)))
        journal.reconcileOutstanding([], now: retryNotBefore)
        #expect(journal.attempts[cancelling.manifest.chunkID] == nil)
        #expect(try journal.canAdmit(cancelling, now: retryNotBefore))
    }

    @Test func peerEpochSurvivesRestartAndOldBackgroundCallbacksCannotReenterANewLibrary() throws {
        var journal = FileAttemptLedger()
        let old = journal.controlGeneration
        #expect(journal.acceptsControlCallback(generation: nil))
        journal.resetPeer()
        let current = journal.controlGeneration
        journal = try JSONDecoder().decode(FileAttemptLedger.self, from: JSONEncoder().encode(journal))
        #expect(!journal.acceptsControlCallback(generation: old))
        #expect(!journal.acceptsControlCallback(generation: nil))
        #expect(journal.acceptsControlCallback(generation: current))
        let scope = UUID()
        journal.bindControlScope(scope)
        #expect(journal.controlGeneration == current)
        journal.bindControlScope(UUID())
        #expect(!journal.acceptsControlCallback(generation: current))
    }

    @Test func formalReceiptDuringCancellationStillWinsAfterTheSDKCopyExits() throws {
        let file = try envelope()
        var state = LinkSubmissionState()
        state.update(activation: .activated, isReachable: true)
        #expect(try state.reserve(file, now: 0) == .submitted)
        state.retireFileAttempt(chunkID: file.manifest.chunkID)
        try state.reconcile([file], now: 901)
        let receipt = try Receipt(receiverDeviceID: UUID(), libraryInstanceID: UUID(), chunkID: file.manifest.chunkID,
            audioSHA256: file.manifest.audioSHA256, manifestSHA256: file.manifestSHA256)
        try state.confirmFileDelivery(receipt)
        try state.reconcile([], now: 902)
        let lateFailure = state.didFinish(chunkID: file.manifest.chunkID, failed: true, now: 903)
        #expect(!lateFailure)
        #expect(try state.reserve(file, now: 10_000) == .alreadySubmitted)
    }

    @Test func corruptAttemptCacheIsPreservedAndRebuiltWithoutChangingAnOriginal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("attempt-journal-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try! FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("attempts.json"), original = root.appendingPathComponent("original")
        try Data([1, 2, 3]).write(to: original)
        let invalid = Data("{bad-journal".utf8)
        try invalid.write(to: url)
        let loaded = try FileAttemptJournal.load(at: url)
        #expect(loaded.recoveredCorruption)
        #expect(!loaded.ledger.acceptsControlCallback(generation: nil))
        #expect(try Data(contentsOf: original) == Data([1, 2, 3]))
        let backups = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.contains("invalid-") }
        #expect(backups.count == 1)
        #expect(try Data(contentsOf: #require(backups.first)) == invalid)
        #expect(try FileAttemptJournal.load(at: url).ledger == loaded.ledger)
        var journal = loaded.ledger
        let file = try envelope(), now = Date()
        try journal.observe(envelope: file, attemptID: nil, completedUnits: 0, now: now)
        #expect(!journal.hasStalledOutstanding(olderThan: FileAttemptLedger.lease, now: now.addingTimeInterval(1)))
    }

    @Test func interactiveAudioBlockEligibilityAllowsActiveQueueAndRejectsConfirmedOrConflictingChunks() throws {
        let file = try envelope(), id = file.manifest.chunkID
        var journal = FileAttemptLedger()
        var state = LinkSubmissionState()
        state.update(activation: .activated, isReachable: true)
        #expect(try journal.allowsInteractiveAudioBlock(for: file))
        #expect(try state.allowsInteractiveAudioBlock(file))

        _ = try journal.begin(file, now: Date(timeIntervalSince1970: 1_000))
        #expect(try state.reserve(file, now: 0) == .submitted)
        // Active WCSessionFileTransfer slot must not block immediate reachable AudioBlock streaming.
        #expect(try journal.allowsInteractiveAudioBlock(for: file))
        #expect(try state.allowsInteractiveAudioBlock(file))

        let conflicting = try ManifestEnvelope(manifest: ChunkManifest(
            sessionID: UUID(), epochID: UUID(), chunkID: id, sourceDeviceID: UUID(),
            sourceBuild: "lease-tests", sequence: 1, frames: FrameRange(start: 0, count: 8),
            timebaseHz: 16_000, wallClockAnchor: Date(), timezoneOffset: 0, codec: .pcmInt16,
            sampleRate: 16_000, channels: 1, decodedFrameCount: 8, byteCount: 16,
            audioSHA256: ContentHash.sha256(Data(repeating: 1, count: 16)), sourceKind: .fixture))
        #expect(throws: LinkError.conflictingTransfer(id)) {
            try journal.allowsInteractiveAudioBlock(for: conflicting)
        }
        #expect(throws: LinkError.conflictingTransfer(id)) {
            try state.allowsInteractiveAudioBlock(conflicting)
        }

        let receipt = try Receipt(receiverDeviceID: UUID(), libraryInstanceID: UUID(), chunkID: id,
            audioSHA256: file.manifest.audioSHA256, manifestSHA256: file.manifestSHA256)
        try state.confirmFileDelivery(receipt)
        journal.confirm(chunkID: id)
        #expect(try !state.allowsInteractiveAudioBlock(file))
    }

    @Test func hasStalledOutstandingDetectsLongZeroProgressWithoutMutatingAttempts() throws {
        let first = try envelope(), second = try envelope()
        let start = Date(timeIntervalSince1970: 10_000)
        let threshold: TimeInterval = 30 * 60
        var journal = FileAttemptLedger()
        #expect(!journal.hasStalledOutstanding(olderThan: threshold, now: start))

        _ = try journal.begin(first, now: start)
        #expect(!journal.hasStalledOutstanding(olderThan: threshold, now: start.addingTimeInterval(29 * 60)))
        #expect(journal.hasStalledOutstanding(olderThan: threshold, now: start.addingTimeInterval(30 * 60)))
        #expect(journal.attempts[first.manifest.chunkID]?.cancellationRequestedAt == nil)
        #expect(journal.attempts[first.manifest.chunkID]?.outstanding == true)

        // Admitting another zero-progress file does not clear a head-of-line stalled queue.
        let secondID = try journal.begin(second, now: start.addingTimeInterval(31 * 60))
        #expect(journal.hasStalledOutstanding(olderThan: threshold, now: start.addingTimeInterval(32 * 60)))

        // Actual byte progress on any outstanding transfer clears the stalled indicator until it stalls again.
        try journal.observe(envelope: second, attemptID: secondID, completedUnits: 1_024, now: start.addingTimeInterval(32 * 60))
        #expect(!journal.hasStalledOutstanding(olderThan: threshold, now: start.addingTimeInterval(35 * 60)))
        #expect(journal.hasStalledOutstanding(olderThan: threshold, now: start.addingTimeInterval(62 * 60)))
    }

    @Test func boundedSingleSlotStallRotationBacksOff15mTo30mTo60mAndResetsOnProgress() throws {
        let first = try envelope(), second = try envelope(), third = try envelope(), fourth = try envelope()
        let start = Date(timeIntervalSince1970: 20_000)
        var journal = FileAttemptLedger()

        let firstID = try journal.begin(first, now: start)
        let secondID = try journal.begin(second, now: start.addingTimeInterval(5))

        // Before 15m: not due yet.
        let before15m = start.addingTimeInterval(15 * 60 - 1)
        #expect(journal.nextStallRotationDelay(now: before15m) == 1)
        #expect(journal.rotateStalledAttempt(now: before15m) == nil)

        // Rotation #1 at +15m: cancels ONLY the single oldest 0-byte slot (`first`).
        let t15m = start.addingTimeInterval(15 * 60)
        #expect(journal.nextStallRotationDelay(now: t15m) == 0)
        #expect(journal.rotateStalledAttempt(now: t15m) == first.manifest.chunkID)
        #expect(journal.stallRotationCount == 1)
        #expect(journal.lastStallRotationAt == t15m)
        #expect(journal.hasCancellingOutstanding)
        #expect(!journal.acceptsFileCallback(chunkID: first.manifest.chunkID, attemptID: firstID))
        #expect(journal.acceptsFileCallback(chunkID: second.manifest.chunkID, attemptID: secondID))
        // Cannot rotate a second slot while the first cancellation is still exiting wcd.
        #expect(journal.nextStallRotationDelay(now: t15m.addingTimeInterval(1)) == nil)
        #expect(journal.rotateStalledAttempt(now: t15m.addingTimeInterval(1)) == nil)

        // Persist across restart while cancelling, then observe SDK dropping `first` and submitting `third`.
        journal = try JSONDecoder().decode(FileAttemptLedger.self, from: JSONEncoder().encode(journal))
        let t15m1 = t15m.addingTimeInterval(1)
        journal.reconcileOutstanding([second.manifest.chunkID], now: t15m1)
        #expect(!journal.hasCancellingOutstanding)
        #expect(try !journal.canAdmit(first, now: t15m1))
        #expect(journal.nextCancelledRetryDelay(now: t15m1) == FileAttemptLedger.cancelledRetryCooldown - 1)
        _ = try journal.begin(third, now: t15m1)

        // Next backoff window is 30m from t15m (i.e. t45m); cannot rotate early even though `second` is >15m old.
        let t44m = t15m.addingTimeInterval(30 * 60 - 60)
        #expect(journal.nextStallRotationDelay(now: t44m) == 60)
        #expect(journal.rotateStalledAttempt(now: t44m) == nil)

        // Rotation #2 at +45m (30m after rotation #1): cancels `second` (oldest), advancing next interval to 60m.
        let t45m = t15m.addingTimeInterval(30 * 60)
        #expect(journal.nextStallRotationDelay(now: t45m) == 0)
        #expect(journal.rotateStalledAttempt(now: t45m) == second.manifest.chunkID)
        #expect(journal.stallRotationCount == 2)
        journal.reconcileOutstanding([third.manifest.chunkID], now: t45m.addingTimeInterval(1))
        let fourthID = try journal.begin(fourth, now: t45m.addingTimeInterval(1))

        // Next backoff window is capped at 60m (t105m).
        let t104m = t45m.addingTimeInterval(60 * 60 - 60)
        #expect(journal.nextStallRotationDelay(now: t104m) == 60)
        #expect(journal.rotateStalledAttempt(now: t104m) == nil)

        // Rotation #3 at +105m (60m after rotation #2): cancels `third`, stays capped at 60m.
        let t105m = t45m.addingTimeInterval(60 * 60)
        #expect(journal.rotateStalledAttempt(now: t105m) == third.manifest.chunkID)
        #expect(journal.stallRotationCount == 3)
        #expect(journal.nextStallRotationInterval == 60 * 60)
        journal.reconcileOutstanding([fourth.manifest.chunkID], now: t105m.addingTimeInterval(1))

        // Real byte progress on any active slot immediately resets the rotation backoff back to 15m.
        try journal.observe(envelope: fourth, attemptID: fourthID, completedUnits: 256, now: t105m.addingTimeInterval(2))
        #expect(journal.stallRotationCount == 0)
        #expect(journal.lastStallRotationAt == nil)
        #expect(journal.nextStallRotationInterval == 15 * 60)
    }

    @Test func singleChunkQueuePreservesRotationBackoffAcrossCancelExitAndResetsOnConfirm() throws {
        let only = try envelope()
        let start = Date(timeIntervalSince1970: 30_000)
        var journal = FileAttemptLedger()
        _ = try journal.begin(only, now: start)

        let t15m = start.addingTimeInterval(15 * 60)
        #expect(journal.rotateStalledAttempt(now: t15m) == only.manifest.chunkID)
        journal.reconcileOutstanding([], now: t15m.addingTimeInterval(1))
        // Emptying outstanding via cancellation must NOT reset the 30m backoff.
        #expect(journal.stallRotationCount == 1)
        #expect(journal.lastStallRotationAt == t15m)

        // After 5m cancelled cooldown, re-admitting the same chunk still honors the 30m rotation backoff.
        let t20m = t15m.addingTimeInterval(FileAttemptLedger.cancelledRetryCooldown)
        journal.reconcileOutstanding([], now: t20m)
        _ = try journal.begin(only, now: t20m)
        #expect(journal.nextStallRotationDelay(now: t20m.addingTimeInterval(15 * 60)) == 600)

        // Durable confirmation resets backoff immediately.
        journal.confirm(chunkID: only.manifest.chunkID)
        #expect(journal.stallRotationCount == 0)
        #expect(journal.lastStallRotationAt == nil)
    }

    @Test func stallRotationPrefersZeroByteSlotOverPartiallyTransferredAndRecoversAfterPartialStall() throws {
        let partial = try envelope(), zeroByte = try envelope()
        let start = Date(timeIntervalSince1970: 40_000)
        var journal = FileAttemptLedger()
        let partialID = try journal.begin(partial, now: start)
        _ = try journal.begin(zeroByte, now: start.addingTimeInterval(5))

        // Partial transfer makes initial byte progress at +10s then freezes permanently.
        let t10s = start.addingTimeInterval(10)
        try journal.observe(envelope: partial, attemptID: partialID, completedUnits: 512, now: t10s)
        // While partial progress is <15m old, queue is considered moving (no rotation yet).
        #expect(journal.nextStallRotationDelay(now: t10s.addingTimeInterval(FileAttemptLedger.lease - 1)) == nil)

        // Once 15m pass with no further bytes, both are stalled; rotation picks the 0-byte slot first.
        let tStalled = t10s.addingTimeInterval(FileAttemptLedger.lease)
        #expect(journal.nextStallRotationDelay(now: tStalled) == 0)
        #expect(journal.rotateStalledAttempt(now: tStalled) == zeroByte.manifest.chunkID)
        journal.reconcileOutstanding([partial.manifest.chunkID], now: tStalled.addingTimeInterval(1))

        // After 30m backoff, the frozen partial transfer is itself eligible for rotation.
        let tNext = tStalled.addingTimeInterval(30 * 60)
        #expect(journal.nextStallRotationDelay(now: tNext) == 0)
        #expect(journal.rotateStalledAttempt(now: tNext) == partial.manifest.chunkID)

        // Verify LinkRetryBackoff.currentDelay peeks without advancing.
        var backoff = LinkRetryBackoff()
        #expect(backoff.currentDelay == 30)
        #expect(backoff.currentDelay == 30)
        #expect(backoff.nextDelay() == 30)
        #expect(backoff.currentDelay == 60)
    }

    private func envelope() throws -> ManifestEnvelope {
        try ManifestEnvelope(manifest: ChunkManifest(sessionID: UUID(), epochID: UUID(), sourceDeviceID: UUID(),
            sourceBuild: "lease-tests", sequence: 0, frames: FrameRange(start: 0, count: 8), timebaseHz: 16_000,
            wallClockAnchor: Date(), timezoneOffset: 0, codec: .pcmInt16, sampleRate: 16_000, channels: 1,
            decodedFrameCount: 8, byteCount: 16, audioSHA256: ContentHash.sha256(Data(repeating: 0, count: 16)), sourceKind: .fixture))
    }
}

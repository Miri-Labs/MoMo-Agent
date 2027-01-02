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

    @Test func boundedSingleSlotStallRotationBacksOff5mTo10mTo20mAndResetsOnProgress() throws {
        let first = try envelope(), second = try envelope(), third = try envelope(), fourth = try envelope()
        let start = Date(timeIntervalSince1970: 20_000)
        var journal = FileAttemptLedger()

        let firstID = try journal.begin(first, now: start)
        let secondID = try journal.begin(second, now: start.addingTimeInterval(5))

        // Before 5m: not due yet.
        let before5m = start.addingTimeInterval(5 * 60 - 1)
        #expect(journal.nextStallRotationDelay(now: before5m) == 1)
        #expect(journal.rotateStalledAttempt(now: before5m) == nil)

        // Rotation #1 at +5m: cancels ONLY the single oldest 0-byte slot (`first`).
        let t5m = start.addingTimeInterval(5 * 60)
        #expect(journal.nextStallRotationDelay(now: t5m) == 0)
        #expect(journal.rotateStalledAttempt(now: t5m) == first.manifest.chunkID)
        #expect(journal.stallRotationCount == 1)
        #expect(journal.lastStallRotationAt == t5m)
        #expect(journal.hasCancellingOutstanding)
        #expect(!journal.acceptsFileCallback(chunkID: first.manifest.chunkID, attemptID: firstID))
        #expect(journal.acceptsFileCallback(chunkID: second.manifest.chunkID, attemptID: secondID))
        // Cannot rotate a second slot immediately; next delay is bounded (10m backoff) rather than nil deadlock.
        #expect(journal.nextStallRotationDelay(now: t5m.addingTimeInterval(1)) == TimeInterval(10 * 60 - 1))
        #expect(journal.rotateStalledAttempt(now: t5m.addingTimeInterval(1)) == nil)

        // Persist across restart while cancelling, then observe SDK dropping `first` and submitting `third`.
        journal = try JSONDecoder().decode(FileAttemptLedger.self, from: JSONEncoder().encode(journal))
        let t5m1 = t5m.addingTimeInterval(1)
        journal.reconcileOutstanding([second.manifest.chunkID], now: t5m1)
        #expect(!journal.hasCancellingOutstanding)
        #expect(try !journal.canAdmit(first, now: t5m1))
        #expect(journal.nextCancelledRetryDelay(now: t5m1) == FileAttemptLedger.cancelledRetryCooldown - 1)
        _ = try journal.begin(third, now: t5m1)

        // Next backoff window is 10m from t5m (i.e. t15m); cannot rotate early even though `second` is >5m old.
        let t14m = t5m.addingTimeInterval(10 * 60 - 60)
        #expect(journal.nextStallRotationDelay(now: t14m) == 60)
        #expect(journal.rotateStalledAttempt(now: t14m) == nil)

        // Rotation #2 at +15m (10m after rotation #1): cancels `second` (oldest), advancing next interval to 20m.
        let t15m = t5m.addingTimeInterval(10 * 60)
        #expect(journal.nextStallRotationDelay(now: t15m) == 0)
        #expect(journal.rotateStalledAttempt(now: t15m) == second.manifest.chunkID)
        #expect(journal.stallRotationCount == 2)
        journal.reconcileOutstanding([third.manifest.chunkID], now: t15m.addingTimeInterval(1))
        let fourthID = try journal.begin(fourth, now: t15m.addingTimeInterval(1))

        // Next backoff window is capped at 20m (t35m).
        let t34m = t15m.addingTimeInterval(20 * 60 - 60)
        #expect(journal.nextStallRotationDelay(now: t34m) == 60)
        #expect(journal.rotateStalledAttempt(now: t34m) == nil)

        // Rotation #3 at +35m (20m after rotation #2): cancels `third`, stays capped at 20m.
        let t35m = t15m.addingTimeInterval(20 * 60)
        #expect(journal.rotateStalledAttempt(now: t35m) == third.manifest.chunkID)
        #expect(journal.stallRotationCount == 3)
        #expect(journal.nextStallRotationInterval == 20 * 60)
        journal.reconcileOutstanding([fourth.manifest.chunkID], now: t35m.addingTimeInterval(1))

        // Real byte progress on any active slot immediately resets the rotation backoff back to 5m.
        try journal.observe(envelope: fourth, attemptID: fourthID, completedUnits: 256, now: t35m.addingTimeInterval(2))
        #expect(journal.stallRotationCount == 0)
        #expect(journal.lastStallRotationAt == nil)
        #expect(journal.nextStallRotationInterval == 5 * 60)
    }

    @Test func cancellingZombieTimesOutAfterGraceWindowAndNeverDeadlocksNextSlotRotation() throws {
        let first = try envelope(), second = try envelope(), third = try envelope()
        let start = Date(timeIntervalSince1970: 25_000)
        var journal = FileAttemptLedger()

        _ = try journal.begin(first, now: start)
        _ = try journal.begin(second, now: start.addingTimeInterval(5))

        // Rotate `first` at +5m, but simulate throttled `wcd` keeping `first` in outstandingFileTransfers.
        let t5m = start.addingTimeInterval(5 * 60)
        #expect(journal.rotateStalledAttempt(now: t5m) == first.manifest.chunkID)
        #expect(journal.hasCancellingOutstanding)

        // Fresh chunk `third` can be admitted immediately while `first` lingers as a zombie.
        _ = try journal.begin(third, now: t5m.addingTimeInterval(1))

        // At +15m (10m backoff matured, well past 3m cancelling grace), `second` MUST rotate even while `first` is still outstanding!
        let t15m = t5m.addingTimeInterval(10 * 60)
        #expect(journal.hasCancellingOutstanding)
        #expect(journal.nextStallRotationDelay(now: t15m) == 0)
        #expect(journal.rotateStalledAttempt(now: t15m) == second.manifest.chunkID)
        #expect(journal.stallRotationCount == 2)
        // Next rotation delay stays bounded (20m backoff) while both zombies linger.
        #expect(journal.nextStallRotationDelay(now: t15m.addingTimeInterval(60)) == TimeInterval(20 * 60 - 60))
    }

    @Test func legacyPersistedCancellationHoldsOffOnlyForCancellingGraceTimeout() throws {
        let start = Date(timeIntervalSince1970: 28_000)
        let cancelling = try envelope(), active = try envelope()
        let cancelledAt = start.addingTimeInterval(6 * 60)
        struct LegacyPayload: Encodable {
            let controlGeneration = UUID()
            let acceptsLegacyControlCallbacks = true
            let controlScopeID: UUID? = nil
            let attempts: [UUID: FileTransferAttempt]
        }
        let encoded = try JSONEncoder().encode(LegacyPayload(attempts: [
            cancelling.manifest.chunkID: FileTransferAttempt(
                chunkID: cancelling.manifest.chunkID, manifestSHA256: cancelling.manifestSHA256,
                attemptID: UUID(), startedAt: start, lastProgressAt: start,
                completedUnits: 0, outstanding: true,
                cancellationRequestedAt: cancelledAt, retryNotBefore: cancelledAt.addingTimeInterval(300)
            ),
            active.manifest.chunkID: FileTransferAttempt(
                chunkID: active.manifest.chunkID, manifestSHA256: active.manifestSHA256,
                attemptID: UUID(), startedAt: start, lastProgressAt: start,
                completedUnits: 0, outstanding: true
            )
        ]))
        var journal = try JSONDecoder().decode(FileAttemptLedger.self, from: encoded)

        // During the 3m cancel grace window, rotation waits for the remaining grace rather than returning nil.
        #expect(journal.nextStallRotationDelay(now: cancelledAt.addingTimeInterval(60)) == 120)
        #expect(journal.rotateStalledAttempt(now: cancelledAt.addingTimeInterval(60)) == nil)

        // Once 3m cancel grace expires, the stalled active slot rotates cleanly even though `cancelling` never exited wcd.
        let graceExpired = cancelledAt.addingTimeInterval(FileAttemptLedger.cancellingGraceTimeout)
        #expect(journal.nextStallRotationDelay(now: graceExpired) == 0)
        #expect(journal.rotateStalledAttempt(now: graceExpired) == active.manifest.chunkID)
    }

    @Test func singleChunkQueuePreservesRotationBackoffAcrossCancelExitAndResetsOnConfirm() throws {
        let only = try envelope()
        let start = Date(timeIntervalSince1970: 30_000)
        var journal = FileAttemptLedger()
        _ = try journal.begin(only, now: start)

        let t5m = start.addingTimeInterval(5 * 60)
        #expect(journal.rotateStalledAttempt(now: t5m) == only.manifest.chunkID)
        journal.reconcileOutstanding([], now: t5m.addingTimeInterval(1))
        // Emptying outstanding via cancellation must NOT reset the 10m backoff.
        #expect(journal.stallRotationCount == 1)
        #expect(journal.lastStallRotationAt == t5m)

        // After 5m cancelled cooldown, re-admitting the same chunk still honors the 10m rotation backoff.
        let t10m = t5m.addingTimeInterval(FileAttemptLedger.cancelledRetryCooldown)
        journal.reconcileOutstanding([], now: t10m)
        _ = try journal.begin(only, now: t10m)
        // Re-admitted at t10m -> stallThreshold due at t15m, backoff from t5m also due at t15m.
        #expect(journal.nextStallRotationDelay(now: t10m.addingTimeInterval(4 * 60)) == 60)
        #expect(journal.nextStallRotationDelay(now: t10m.addingTimeInterval(5 * 60)) == 0)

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
        // While partial progress is <5m old, queue is considered moving (no rotation yet).
        #expect(journal.nextStallRotationDelay(now: t10s.addingTimeInterval(FileAttemptLedger.stallThreshold - 1)) == nil)

        // Once 5m pass with no further bytes, both are stalled; rotation picks the 0-byte slot first.
        let tStalled = t10s.addingTimeInterval(FileAttemptLedger.stallThreshold)
        #expect(journal.nextStallRotationDelay(now: tStalled) == 0)
        #expect(journal.rotateStalledAttempt(now: tStalled) == zeroByte.manifest.chunkID)
        journal.reconcileOutstanding([partial.manifest.chunkID], now: tStalled.addingTimeInterval(1))

        // After 10m backoff, the frozen partial transfer is itself eligible for rotation.
        let tNext = tStalled.addingTimeInterval(10 * 60)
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

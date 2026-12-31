import Foundation
import Testing
import MoMoContracts

struct CaptureLeaseTests {
    // MARK: - Algebraic CRDT Join-Semilattice Properties

    @Test func mergeSatisfiesStrictTotalOrderCommutativityAssociativityAndIdempotency() {
        let lamports: [UInt64] = [0, 1, 2, 5, .max]
        let holders: [DeviceRole?] = [nil, .phone, .watch]
        let writers: [DeviceRole] = [.phone, .watch]
        var all: [CaptureLease] = []
        for l in lamports {
            for h in holders {
                for w in writers {
                    all.append(CaptureLease(holder: h, lamport: l, writer: w))
                }
            }
        }

        for a in all {
            #expect(CaptureLease.merge(a, a) == a)
            #expect(!a.supersedes(a))
            for b in all {
                // Commutativity
                #expect(CaptureLease.merge(a, b) == CaptureLease.merge(b, a))
                // Antisymmetry & totality on distinct elements
                if a != b {
                    #expect(a.supersedes(b) != b.supersedes(a))
                }
            }
        }

        // Associativity across representative triples (including ties and max saturation)
        let sample = [
            CaptureLease.initial,
            CaptureLease(holder: nil, lamport: 5, writer: .phone),
            CaptureLease(holder: nil, lamport: 5, writer: .watch),
            CaptureLease(holder: .phone, lamport: 5, writer: .phone),
            CaptureLease(holder: .watch, lamport: 5, writer: .watch),
            CaptureLease(holder: .phone, lamport: 6, writer: .phone),
            CaptureLease(holder: .watch, lamport: 6, writer: .watch),
        ]
        for a in sample {
            for b in sample {
                for c in sample {
                    let lhs = CaptureLease.merge(CaptureLease.merge(a, b), c)
                    let rhs = CaptureLease.merge(a, CaptureLease.merge(b, c))
                    #expect(lhs == rhs)
                }
            }
        }

        // Saturation at UInt64.max never wraps back to 0.
        let maxLease = CaptureLease(holder: .phone, lamport: .max, writer: .phone)
        #expect(maxLease.next(holder: .watch, by: .watch) == CaptureLease(holder: .watch, lamport: .max, writer: .watch))
    }

    // MARK: - Tie-Break & Concurrency Semantics

    @Test func offlineConcurrentEqualLamportTieBreakAwardsWatch() {
        let phone = CaptureLease(holder: .phone, lamport: 6, writer: .phone)
        let watch = CaptureLease(holder: .watch, lamport: 6, writer: .watch)

        #expect(CaptureLease.merge(phone, watch) == watch)
        #expect(CaptureLease.merge(watch, phone) == watch)

        // Phone yields to Watch.
        let phoneView = CaptureLease.reconcile(local: phone, remote: watch, localRole: .phone, isLocalCapturing: true)
        #expect(phoneView.merged == watch)
        #expect(phoneView.didChange)
        #expect(phoneView.shouldYieldToPeer)
        #expect(!phoneView.shouldReassertLocalWin)

        // Watch keeps recording and reasserts its winning lease back to Phone.
        let watchView = CaptureLease.reconcile(local: watch, remote: phone, localRole: .watch, isLocalCapturing: true)
        #expect(watchView.merged == watch)
        #expect(!watchView.didChange)
        #expect(!watchView.shouldYieldToPeer)
        #expect(watchView.shouldReassertLocalWin)
    }

    @Test func offlineActiveClaimBeatsReleaseAtEqualLamport() {
        // Watch stopped offline (L=5, nil) while Phone claimed (L=5, .phone) -> Phone wins.
        let phoneClaim = CaptureLease(holder: .phone, lamport: 5, writer: .phone)
        let watchRelease = CaptureLease(holder: nil, lamport: 5, writer: .watch)
        #expect(CaptureLease.merge(phoneClaim, watchRelease) == phoneClaim)

        // Phone stopped offline (L=5, nil) while Watch started (L=5, .watch) -> Watch wins.
        let watchClaim = CaptureLease(holder: .watch, lamport: 5, writer: .watch)
        let phoneRelease = CaptureLease(holder: nil, lamport: 5, writer: .phone)
        #expect(CaptureLease.merge(watchClaim, phoneRelease) == watchClaim)
    }

    // MARK: - Boundary Matrix Scenarios

    @Test func offlineRapidPhoneToggleToWatchNeverKillsActiveWatch() {
        // Watch offline at (5, .watch); Phone toggled .phone (6, .phone) then back to .watch (7, nil, .phone).
        // applicationContext overwrote (6, .phone) with (7, nil, .phone); Watch merges and keeps recording.
        let watchLocal = CaptureLease(holder: .watch, lamport: 5, writer: .watch)
        let phoneReleased = CaptureLease(holder: nil, lamport: 7, writer: .phone)
        let outcome = CaptureLease.reconcile(
            local: watchLocal,
            remote: phoneReleased,
            localRole: .watch,
            isLocalCapturing: true
        )
        #expect(outcome.merged == phoneReleased)
        #expect(outcome.didChange)
        #expect(!outcome.shouldYieldToPeer)
        #expect(!outcome.shouldSuppressAutoResume)
    }

    @Test func lateStalePhoneLeaseNeverKillsImmediatelyRestartedOrResumedWatch() {
        // Phone claimed (6, .phone); Watch re-tapped Start/Resume within 0-5s -> (7, .watch).
        // Delayed (6, .phone) arriving later cannot stop Watch.
        let watchResumed = CaptureLease(holder: .watch, lamport: 7, writer: .watch)
        let stalePhone = CaptureLease(holder: .phone, lamport: 6, writer: .phone)
        let outcome = CaptureLease.reconcile(
            local: watchResumed,
            remote: stalePhone,
            localRole: .watch,
            isLocalCapturing: true
        )
        #expect(outcome.merged == watchResumed)
        #expect(!outcome.didChange)
        #expect(!outcome.shouldYieldToPeer)
        #expect(outcome.shouldReassertLocalWin)
    }

    @Test func coldLaunchPhoneSuppressesAutoResumeWhenWatchTookOverAndStopped() {
        // Phone was killed holding (5, .phone). Watch started (6, .watch) and later stopped (7, nil, .watch).
        let phonePersisted = CaptureLease(holder: .phone, lamport: 5, writer: .phone)
        let watchStopped = CaptureLease(holder: nil, lamport: 7, writer: .watch)

        // Cold launch (not yet capturing) suppresses auto-resume so Phone does not hijack mic.
        let coldOutcome = CaptureLease.reconcile(
            local: phonePersisted,
            remote: watchStopped,
            localRole: .phone,
            isLocalCapturing: false
        )
        #expect(coldOutcome.merged == watchStopped)
        #expect(!coldOutcome.shouldYieldToPeer)
        #expect(coldOutcome.shouldSuppressAutoResume)

        // While actively recording on Phone, a release (holder == nil) does not unexpectedly stop Phone.
        let activeOutcome = CaptureLease.reconcile(
            local: phonePersisted,
            remote: watchStopped,
            localRole: .phone,
            isLocalCapturing: true
        )
        #expect(!activeOutcome.shouldYieldToPeer)
        #expect(!activeOutcome.shouldSuppressAutoResume)
    }

    @Test func pausedWatchResumeTakesOverFromPhoneRegardlessOfDurationOrClockSkew() {
        // Watch paused (6, nil), Phone claimed (7, .phone), Watch resumed after 10 minutes -> (8, .watch).
        let phone = CaptureLease(holder: .phone, lamport: 7, writer: .phone)
        let watchResumed = phone.next(holder: .watch, by: .watch)
        let outcome = CaptureLease.reconcile(
            local: phone,
            remote: watchResumed,
            localRole: .phone,
            isLocalCapturing: true
        )
        #expect(outcome.merged == watchResumed)
        #expect(outcome.shouldYieldToPeer)
    }

    @Test func cosmeticWatchRecencyWarningRespects30MinuteWindow() throws {
        let now = Date(timeIntervalSince1970: 1_800_100_000)
        func snapshot(sampledAt: Date, activity: WatchCaptureActivity) throws -> StatusSnapshot {
            let sid = activity == .idle ? nil : UUID()
            let eid = activity == .recording ? UUID() : nil
            return try StatusSnapshot(
                sourceDeviceID: UUID(),
                sourceBuild: "215",
                sourceStoreInstanceID: UUID(),
                revision: 1,
                sampledAt: sampledAt,
                payload: .watch(try WatchCaptureStatus(
                    receiverLibraryInstanceID: UUID(),
                    sessionID: sid,
                    epochID: eid,
                    activity: activity,
                    capturedDuration: sid == nil ? 0 : 12,
                    sealedDuration: 0,
                    pendingChunkCount: 0,
                    pendingBytes: 0,
                    lastSampleFrame: activity == .recording ? 16_000 : nil,
                    timebaseHz: activity == .recording ? 16_000 : nil,
                    audioBatchVersion: 1,
                    captureLease: CaptureLease(holder: .watch, lamport: 3, writer: .watch)
                ))
            )
        }

        // Within 30 min -> recently active
        let recent = try snapshot(sampledAt: now.addingTimeInterval(-20 * 60), activity: .recording)
        #expect(CaptureLease.isWatchRecentlyActive(snapshot: recent, restored: false, observedAt: now.addingTimeInterval(-20 * 60), now: now))

        // Beyond 30 min -> dead/unworn Watch, no noisy orange warning
        let stale = try snapshot(sampledAt: now.addingTimeInterval(-31 * 60), activity: .recording)
        #expect(!CaptureLease.isWatchRecentlyActive(snapshot: stale, restored: false, observedAt: now.addingTimeInterval(-31 * 60), now: now))

        // Idle -> never recently active
        let idle = try snapshot(sampledAt: now.addingTimeInterval(-5), activity: .idle)
        #expect(!CaptureLease.isWatchRecentlyActive(snapshot: idle, restored: false, observedAt: now.addingTimeInterval(-5), now: now))
    }

    @Test func statusSnapshotsRoundTripCaptureLeaseAndIgnoreLegacyFields() throws {
        let lease = CaptureLease(holder: .phone, lamport: 9, writer: .phone)
        let library = UUID()
        let phone = try PhoneArchiveStatus(
            libraryInstanceID: library,
            recordingCount: 2,
            pendingAnalysisCount: 0,
            pendingReceiptCount: 1,
            captureLease: lease
        )
        let decodedPhone = try WireJSON.decode(PhoneArchiveStatus.self, from: WireJSON.encode(phone))
        #expect(decodedPhone == phone)
        #expect(decodedPhone.captureLease == lease)

        let watch = try WatchCaptureStatus(
            receiverLibraryInstanceID: library,
            sessionID: nil,
            epochID: nil,
            activity: .idle,
            capturedDuration: 0,
            sealedDuration: 0,
            pendingChunkCount: 0,
            pendingBytes: 0,
            audioBatchVersion: 1,
            captureLease: lease
        )
        let decodedWatch = try WireJSON.decode(WatchCaptureStatus.self, from: WireJSON.encode(watch))
        #expect(decodedWatch == watch)
        #expect(decodedWatch.captureLease == lease)

        // Legacy v1.0.11 Watch payload carrying `supportsRemoteStop: true` and no `captureLease` decodes cleanly.
        let legacyJSON = """
        {"activity":"idle","capturedDuration":0,"sealedDuration":0,"pendingChunkCount":0,"pendingBytes":0,"audioBatchVersion":1,"supportsRemoteStop":true}
        """
        let legacyWatch = try WireJSON.decode(WatchCaptureStatus.self, from: Data(legacyJSON.utf8))
        #expect(legacyWatch.captureLease == nil)
        #expect(legacyWatch.activity == .idle)
    }
}

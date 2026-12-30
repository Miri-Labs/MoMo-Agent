import AVFoundation
import CryptoKit
import Foundation
import Observation
import OSLog
import UIKit
import MoMoAgentClient
import MoMoArchive
import MoMoContracts

/// Mac-as-Backend audio relay coordinator on iPhone.
///
/// iPhone no longer runs any local ASR, diarization, or speaker embedding models.
/// Instead, whenever Apple Watch or Bluetooth Earphone audio chunks arrive in `ArchiveStore`,
/// this coordinator verifies local `manifest.audioSHA256` integrity, auto-transcodes oversized
/// chunks (> 460 KB) into cached deterministic 16 kHz mono AAC so every upload stays below
/// Relay's 512 KB cap and retries remain bit-identical, validates Mac's returned receipt
/// `(chunkId, sha256)` before allowing local Retention pruning, isolates poison chunks with
/// exponential backoff, serializes transcript syncs with persisted source revisions, and
/// collaborates cleanly under `PhoneContextDelivery`'s single OS background budget.
@MainActor @Observable
final class AudioUploadCoordinator {
    enum UploadError: LocalizedError {
        case corruptedLocalAudio(expectedSHA: String, actualSHA: String)
        case transcodeFailed(String)
        case receiptIntegrityMismatch(expectedChunkID: String, expectedSHA: String)
        case transientDeliveryIncomplete(String)

        var errorDescription: String? {
            switch self {
            case .corruptedLocalAudio:
                return String(localized: "本地录音原音校验异常，暂不上传以防覆盖。")
            case .transcodeFailed(let reason):
                return String(localized: "音频压缩转码失败：\(reason)")
            case .receiptIntegrityMismatch:
                return String(localized: "Mac 音频上传回执校验不一致，保留本地原音等待重试。")
            case .transientDeliveryIncomplete(let msg):
                return msg
            }
        }
    }

    private nonisolated static let relaySafeMaxBytes = 460 * 1024
    private nonisolated static let relayHardCapBytes = 512 * 1024
    private nonisolated static let maxFetchBatchLimit = 24
    // Start with 1 chunk (~200 KB) so high-RTT DERP links never stall on a cold 4-chunk batch;
    // AIMD ramps to 4 -> 12x2 immediately when direct/LAN throughput exceeds mediumThroughputBytesPerSec.
    private nonisolated static let initialBatchChunks = 1
    private nonisolated static let initialBatchBytes = 500_000
    private nonisolated static let mediumBatchChunks = 4
    private nonisolated static let mediumBatchBytes = 1_000_000
    private nonisolated static let maxChunksPerHTTPBatch = 12
    private nonisolated static let maxBytesPerHTTPBatch = 3_200_000
    private nonisolated static let maxConcurrentBatchUploads = 2
    private nonisolated static let maxConcurrentSingleUploads = 3
    private nonisolated static let maxConcurrentPrepares = 4
    private nonisolated static let fastThroughputBytesPerSec: Double = 400_000
    private nonisolated static let mediumThroughputBytesPerSec: Double = 120_000

    private(set) var pendingCount = 0
    private(set) var uploadedCount = 0
    private(set) var failedCount = 0
    private(set) var permanentFailedCount = 0
    private(set) var isUploading = false
    private(set) var isBackfillingOlderAudio = false
    private(set) var lastUploadedAt: Date?
    private(set) var lastSyncedTranscriptsAt: Date?
    var macStatus: MacTranscriptionStatus? {
        guard case .connected(let status) = speechStatusProvider()?.state else { return nil }
        return status
    }
    private(set) var lastError: String?

    /// Synchronous optimistic flag set the moment a new chunk arrives so `PhoneContextDelivery`
    /// sees `needsDelivery() == true` before the async count query completes.
    @ObservationIgnored private var pendingUploadHint = false

    var hasPendingWork: Bool {
        pendingUploadHint || pendingCount > 0 || failedCount > 0
    }

    /// True when the link is currently slow (e.g. Tailscale DERP) and audio uploads are
    /// actively running or have fresh pending work (excluding idle backed-off `failedCount`).
    var shouldDeferBulkBackgroundSync: Bool {
        slowLinkBreatherRequired && (isUploading || pendingUploadHint || pendingCount > 0)
    }

    @ObservationIgnored private let archive: ArchiveStore
    @ObservationIgnored private let speechStatusProvider: @MainActor () -> MacSpeechStatusProbe?
    @ObservationIgnored private let deviceID: UUID
    @ObservationIgnored private let onTranscriptsUpdated: @MainActor () async -> Void
    @ObservationIgnored private let onLinkFailure: @MainActor (Error) -> Void
    @ObservationIgnored private let onAuthenticationRequired: @MainActor (Error) -> Void
    @ObservationIgnored private let shouldYieldForPriorityTransfer: @MainActor () -> Bool
    /// True during a voice conversation: transcribing new audio would slow the voice on the same Mac.
    @ObservationIgnored private let shouldHoldUploads: @MainActor () -> Bool
    @ObservationIgnored private var uploadTask: Task<Error?, Never>?
    @ObservationIgnored private var uploadTaskToken = UUID()
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var syncTaskToken = UUID()
    @ObservationIgnored private var drainingSyncTask: Task<Void, Never>?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var retryScheduled = false
    @ObservationIgnored private var knownSourceRevisions: [String: String] = [:]
    @ObservationIgnored private var knownEventHashes: [String: String] = [:]
    @ObservationIgnored private var hydratedSourceRevisions = false
    @ObservationIgnored private var batchEndpointSupported: Bool?
    @ObservationIgnored private var deltaEndpointSupported: Bool?
    @ObservationIgnored private var uploadsSinceOldestBackfill = 0
    @ObservationIgnored private var consecutiveTransportOutages = 0
    @ObservationIgnored private(set) var adaptiveMaxChunksPerBatch = initialBatchChunks
    @ObservationIgnored private(set) var adaptiveMaxBytesPerBatch = initialBatchBytes
    @ObservationIgnored private(set) var adaptiveMaxConcurrentBatches = 1
    @ObservationIgnored private(set) var adaptiveMaxConcurrentSingles = 1
    @ObservationIgnored private var slowLinkBreatherRequired = false
    @ObservationIgnored private var consecutiveBatchTimeouts = 0
    @ObservationIgnored private var consecutiveFastBatches = 0
    @ObservationIgnored private var lastUploadBytesPerSec: Double?
    @ObservationIgnored private var recentTimeout408Count = 0
    @ObservationIgnored private var recentConflict409Count = 0
    @ObservationIgnored private let logger = Logger(subsystem: "com.momoagent.ios", category: "MacAudioRelay")

    init(
        archive: ArchiveStore,
        deviceID: UUID,
        speechStatusProvider: @escaping @MainActor () -> MacSpeechStatusProbe?,
        onTranscriptsUpdated: @escaping @MainActor () async -> Void = {},
        onLinkFailure: @escaping @MainActor (Error) -> Void = { _ in },
        onAuthenticationRequired: @escaping @MainActor (Error) -> Void = { _ in },
        shouldYieldForPriorityTransfer: @escaping @MainActor () -> Bool = { false },
        shouldHoldUploads: @escaping @MainActor () -> Bool = { false }
    ) {
        self.archive = archive
        self.deviceID = deviceID
        self.speechStatusProvider = speechStatusProvider
        self.onTranscriptsUpdated = onTranscriptsUpdated
        self.onLinkFailure = onLinkFailure
        self.onAuthenticationRequired = onAuthenticationRequired
        self.shouldYieldForPriorityTransfer = shouldYieldForPriorityTransfer
        self.shouldHoldUploads = shouldHoldUploads
    }

    func notePendingUploadArrived() {
        pendingUploadHint = true
    }

    private func resetAdaptiveSizing(preserveSlowLink: Bool = false) {
        consecutiveTransportOutages = 0
        batchEndpointSupported = nil
        deltaEndpointSupported = nil
        adaptiveMaxChunksPerBatch = Self.initialBatchChunks
        adaptiveMaxBytesPerBatch = Self.initialBatchBytes
        adaptiveMaxConcurrentBatches = 1
        adaptiveMaxConcurrentSingles = 1
        let keepSlow = preserveSlowLink
            && slowLinkBreatherRequired
            && (lastUploadBytesPerSec.map { $0 < Self.mediumThroughputBytesPerSec } ?? true)
        slowLinkBreatherRequired = keepSlow
        consecutiveBatchTimeouts = 0
        consecutiveFastBatches = 0
    }

    private func recordSuccessfulTransfer(
        bytes: Int,
        elapsedSeconds: TimeInterval,
        fromBatch: Bool = false,
        batchChunkCount: Int = 1
    ) {
        guard bytes > 0 else { return }
        if fromBatch {
            consecutiveBatchTimeouts = 0
        }
        let elapsed = max(0.005, elapsedSeconds)
        let throughput = Double(bytes) / elapsed
        lastUploadBytesPerSec = throughput
        // If multi-chunk batches have already timed out repeatedly in this session, stay in
        // single-chunk mode until network recovery or foreground reset to avoid oscillating.
        if consecutiveBatchTimeouts >= 2 {
            consecutiveFastBatches = 0
            adaptiveMaxChunksPerBatch = 1
            adaptiveMaxBytesPerBatch = Self.initialBatchBytes
            adaptiveMaxConcurrentBatches = 1
            adaptiveMaxConcurrentSingles = 1
            slowLinkBreatherRequired = throughput < Self.mediumThroughputBytesPerSec
            return
        }
        if throughput >= Self.fastThroughputBytesPerSec {
            if adaptiveMaxChunksPerBatch <= 1 {
                // Gradual AIMD recovery: step 1 -> 4 before escalating to 12x2.
                adaptiveMaxChunksPerBatch = Self.mediumBatchChunks
                adaptiveMaxBytesPerBatch = Self.initialBatchBytes
                adaptiveMaxConcurrentBatches = 1
                adaptiveMaxConcurrentSingles = 2
                consecutiveFastBatches = (fromBatch && batchChunkCount >= 2) ? 1 : 0
            } else if fromBatch {
                // Raise medium byte budget to 900 KB first so large (~300 KB) Watch chunks actually
                // prove a multi-chunk medium batch before escalating to 12x2 (3.2 MB x 2).
                if adaptiveMaxBytesPerBatch < Self.mediumBatchBytes {
                    adaptiveMaxBytesPerBatch = Self.mediumBatchBytes
                }
                if batchChunkCount >= 2 {
                    consecutiveFastBatches += 1
                    if consecutiveFastBatches >= 2 {
                        adaptiveMaxChunksPerBatch = Self.maxChunksPerHTTPBatch
                        adaptiveMaxBytesPerBatch = Self.maxBytesPerHTTPBatch
                        adaptiveMaxConcurrentBatches = Self.maxConcurrentBatchUploads
                        adaptiveMaxConcurrentSingles = Self.maxConcurrentSingleUploads
                    }
                }
            }
            slowLinkBreatherRequired = false
        } else if throughput >= Self.mediumThroughputBytesPerSec {
            consecutiveFastBatches = 0
            adaptiveMaxChunksPerBatch = Self.mediumBatchChunks
            adaptiveMaxBytesPerBatch = Self.mediumBatchBytes
            adaptiveMaxConcurrentBatches = 1
            adaptiveMaxConcurrentSingles = 2
            slowLinkBreatherRequired = false
        } else {
            // Slow link (e.g. Tailscale DERP at 10-80 KB/s): send 1 chunk serially at a time
            // with a short breather between chunks so chat/SSE never suffer bufferbloat or 5s SOCKS5 timeouts.
            consecutiveFastBatches = 0
            adaptiveMaxChunksPerBatch = 1
            adaptiveMaxBytesPerBatch = Self.initialBatchBytes
            adaptiveMaxConcurrentBatches = 1
            adaptiveMaxConcurrentSingles = 1
            slowLinkBreatherRequired = true
        }
    }

    private func downshiftAfterTransportFailure(batchTimedOut: Bool = false) {
        if batchTimedOut {
            consecutiveBatchTimeouts += 1
        }
        consecutiveFastBatches = 0
        adaptiveMaxChunksPerBatch = 1
        adaptiveMaxBytesPerBatch = Self.initialBatchBytes
        adaptiveMaxConcurrentBatches = 1
        adaptiveMaxConcurrentSingles = 1
        slowLinkBreatherRequired = true
    }

    func foreground() {
        guard pollTask == nil else { return }
        resetAdaptiveSizing(preserveSlowLink: true)
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.refreshCounts()
            // Sync latest Mac transcripts FIRST before launching bulk 200 KB audio uploads so
            // slow DERP links are never bloated during foreground startup.
            await self.syncRemoteTranscriptsFromMac(maxWait: .seconds(10))
            if !Task.isCancelled {
                self.requestUpload()
            }
        }
        pollTask = Task(priority: .utility) { [weak self] in
            // Let the startup Task above complete its initial transcript pull first so foreground
            // entry never double-fires `/context/v1/sources`.
            try? await Task.sleep(for: .seconds(8))
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshCounts()
                let busyUploading = self.isUploading || self.pendingCount > 0 || self.failedCount > 0
                let hasUnsettledRemote: Bool
                if busyUploading {
                    hasUnsettledRemote = true
                } else if let unsettled = try? await self.archive.uploadedUnsettledMacAudioChunks(limit: 1) {
                    hasUnsettledRemote = !unsettled.isEmpty
                } else {
                    hasUnsettledRemote = false
                }
                let syncInterval: TimeInterval = (busyUploading || hasUnsettledRemote) ? 10 : 45
                let last = self.lastSyncedTranscriptsAt ?? .distantPast
                let shouldSyncTranscripts = Date().timeIntervalSince(last) >= syncInterval
                if shouldSyncTranscripts && self.syncTask == nil {
                    Task(priority: .utility) { [weak self] in
                        await self?.syncRemoteTranscriptsFromMac()
                    }
                }
                // Only wake upload loop when a client is contactable, transcript sync is not actively
                // occupying the link, counts report work, and at least one due chunk exists.
                var hasDuePending = false
                if !self.isUploading,
                   self.syncTask == nil,
                   (self.pendingCount > 0 || self.failedCount > 0),
                   self.speechStatusProvider() != nil,
                   let due = try? await self.archive.pendingMacAudioUploads(limit: 1),
                   !due.isEmpty {
                    hasDuePending = true
                    self.requestUpload()
                }
                let sleepSeconds: Double
                if !self.isUploading && hasDuePending {
                    sleepSeconds = 3
                } else if !self.isUploading && self.speechStatusProvider() != nil && (self.pendingCount > 0 || self.failedCount > 0) {
                    // Chunks are parked in short (3s-20s) retry backoff; wake promptly once due
                    // instead of stranding retries behind a 10-20s idle poll timer.
                    sleepSeconds = 4
                } else if self.isUploading || hasUnsettledRemote {
                    sleepSeconds = 10
                } else {
                    sleepSeconds = 20
                }
                try? await Task.sleep(for: .seconds(sleepSeconds))
            }
        }
    }

    func background() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// Invoked when `NWPathMonitor` reports a newly satisfied network path so transient backoff
    /// timers clear immediately and pending chunks resume without waiting for the next timer tick.
    func handleNetworkPathRecovered() {
        Task { [weak self] in
            guard let self else { return }
            self.resetAdaptiveSizing(preserveSlowLink: false)
            try? await self.archive.resetTransientMacAudioUploadBackoff()
            await self.refreshCounts()
            if self.pendingCount > 0 || self.failedCount > 0 {
                self.requestUpload()
            }
            if self.lastSyncedTranscriptsAt == nil && self.syncTask == nil {
                Task { [weak self] in
                    await self?.syncRemoteTranscriptsFromMac()
                }
            }
        }
    }

    func retryNow() {
        lastError = nil
        resetAdaptiveSizing(preserveSlowLink: false)
        Task { [weak self] in
            guard let self else { return }
            try? await self.archive.resetTransientMacAudioUploadBackoff()
            await self.refreshCounts()
            self.requestUpload()
        }
    }

    func cancelUpload() {
        retryScheduled = false
        uploadTask?.cancel()
    }

    /// Cancels both upload and transcript-sync tasks immediately on route/store replacement so
    /// stale requests on the old client cannot leak errors or block immediate restarts on the new route.
    func cancelActiveNetworkWork() {
        retryScheduled = false
        uploadTaskToken = UUID()
        uploadTask?.cancel()
        uploadTask = nil
        syncTaskToken = UUID()
        if let existingSync = syncTask {
            existingSync.cancel()
            drainingSyncTask = existingSync
            syncTask = nil
        }
        isUploading = false
        isBackfillingOlderAudio = false
    }

    func requestUpload() {
        guard uploadTask == nil else {
            retryScheduled = true
            return
        }
        let token = UUID()
        uploadTaskToken = token
        uploadTask = Task(priority: .utility) { [weak self] in
            guard let self else { return nil }
            defer {
                if self.uploadTaskToken == token {
                    self.uploadTask = nil
                    if self.retryScheduled, !Task.isCancelled {
                        self.retryScheduled = false
                        self.requestUpload()
                    }
                }
            }
            return await self.runSerializedUploadLoop(token: token, ownsBackgroundGrant: true, requestTimeout: 45, syncAfterUpload: true)
        }
    }

    /// Awaits any in-flight upload pass or starts a single serialized pass (prevents concurrent double-upload).
    func drainUploadQueue() async {
        if let existing = uploadTask {
            retryScheduled = true
            _ = await existing.value
            while let followUp = uploadTask {
                _ = await followUp.value
            }
            return
        }
        requestUpload()
        while let current = uploadTask {
            _ = await current.value
        }
    }

    /// Background delivery entry point owned by `PhoneContextDelivery` (single 25s OS background grant).
    /// Strictly serializes against any in-flight upload without spawning concurrent passes, respects the
    /// overall pass deadline so chunks are never launched only to be killed mid-body into HTTP 408 at
    /// `expire()`, skips full history transcript pulls during the upload pass, and throws on
    /// transient/auth failures so `PhoneContextDelivery` reports `success = false` and keeps
    /// `BGProcessingTask` scheduled.
    func deliverInBackgroundPass(deadline: ContinuousClock.Instant? = nil) async throws {
        let passDeadline = deadline ?? ContinuousClock.now.advanced(by: .seconds(25))
        let uploadDeadline = passDeadline.advanced(by: .seconds(-2))
        if slowLinkBreatherRequired {
            // On slow DERP links, serialize audio upload before transcript pull so a 25s
            // OS background grant is never saturated by concurrent uploads + source fetches.
            let failure = try await runBackgroundUploadPass(deadline: uploadDeadline)
            try Task.checkCancellation()
            let skipSync = failure.map {
                let kind = Self.classifyUploadError($0)
                return kind == .transportOutage || kind == .unauthorized
            } ?? false
            let remainingForSync = Self.secondsRemaining(until: passDeadline.advanced(by: .seconds(-1.5)))
            if !skipSync && remainingForSync >= 2.0 {
                await syncRemoteTranscriptsFromMac(
                    maxWait: .seconds(min(8.0, remainingForSync)),
                    cancelOnTimeout: true,
                    quickBackground: true
                )
                try Task.checkCancellation()
            }
            if let failure { throw failure }
            return
        }
        let syncBudget = max(3.0, min(22.0, Self.secondsRemaining(until: uploadDeadline)))
        async let transcriptSync: Void = syncRemoteTranscriptsFromMac(
            maxWait: .seconds(syncBudget), cancelOnTimeout: true, quickBackground: true
        )
        let failure: Error?
        do {
            failure = try await runBackgroundUploadPass(deadline: uploadDeadline)
        } catch {
            await transcriptSync
            throw error
        }
        try Task.checkCancellation()
        await transcriptSync
        try Task.checkCancellation()
        if let failure { throw failure }
    }

    nonisolated static func secondsRemaining(
        until deadline: ContinuousClock.Instant,
        now: ContinuousClock.Instant = .now
    ) -> Double {
        let delta = now.duration(to: deadline)
        let (secs, atto) = delta.components
        return Double(secs) + Double(atto) / 1e18
    }

    /// Estimates whether another background chunk upload can complete before `PhoneContextDelivery`
    /// expires and calls `suspendSessions()` (which otherwise strands the Mac body read into HTTP 408).
    nonisolated static func canFitNextBackgroundUpload(
        chunkBytes: Int,
        measuredBytesPerSec: Double?,
        remainingSeconds: Double,
        uploadedAny: Bool
    ) -> Bool {
        if !uploadedAny {
            if let bps = measuredBytesPerSec, bps.isFinite, bps > 0 {
                let rawSeconds = Double(max(1, chunkBytes)) / bps
                // Never launch even the first chunk when recent measured throughput proves the
                // remaining background grant cannot plausibly finish the body (avoids guaranteed
                // mid-body kill into HTTP 408 on PhoneContextDelivery.expire()). Cap at 10s so a
                // fresh 23s pass can still probe whether a previously slow link has recovered.
                let firstChunkNeeded = min(10.0, max(3.0, rawSeconds * 0.9 + 1.0))
                return remainingSeconds >= firstChunkNeeded
            }
            return remainingSeconds >= 3.0
        }
        let estimatedNeeded: Double
        if let bps = measuredBytesPerSec, bps.isFinite, bps > 0 {
            let rawSeconds = Double(max(1, chunkBytes)) / bps
            estimatedNeeded = min(20.0, max(2.5, rawSeconds * 1.25 + 1.5))
        } else {
            estimatedNeeded = 4.0
        }
        return remainingSeconds >= estimatedNeeded
    }

    private func runBackgroundUploadPass(deadline: ContinuousClock.Instant) async throws -> Error? {
        // Prevent any active foreground pass's defer from spawning an extra foreground grant behind our back.
        retryScheduled = false
        while let existing = uploadTask {
            let err = await existing.value
            try Task.checkCancellation()
            if let err {
                return err
            }
        }
        let token = UUID()
        uploadTaskToken = token
        let task = Task<Error?, Never> { [weak self] in
            guard let self else { return CancellationError() }
            defer {
                if self.uploadTaskToken == token {
                    self.uploadTask = nil
                }
            }
            var lastFailure: Error?
            repeat {
                self.retryScheduled = false
                if let err = await self.runSerializedUploadLoop(
                    token: token,
                    ownsBackgroundGrant: false,
                    requestTimeout: 20,
                    syncAfterUpload: false,
                    backgroundDeadline: deadline
                ) {
                    lastFailure = err
                    break
                }
            } while self.retryScheduled && !Task.isCancelled && ContinuousClock.now < deadline
            return lastFailure
        }
        uploadTask = task
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Privacy-safe audio upload queue snapshot for diagnostics uploads (counts, rates, and relative ages only).
    func relayDiagnosticsSummary(now: Date = Date()) async -> [String: String] {
        await refreshCounts()
        let ageSummary = (try? await archive.macAudioUploadAgeSummary(now: now)) ?? MacAudioUploadAgeSummary()
        var summary: [String: String] = [
            "audio_pending_count": String(pendingCount),
            "audio_uploaded_count": String(uploadedCount),
            "audio_failed_count": String(failedCount),
            "audio_permanent_failed_count": String(permanentFailedCount),
            "audio_unsettled_count": String(ageSummary.unsettledCount),
            "audio_is_uploading": isUploading ? "true" : "false",
            "audio_is_backfilling": isBackfillingOlderAudio ? "true" : "false",
            "audio_adaptive_batch_chunks": String(adaptiveMaxChunksPerBatch),
            "audio_slow_link": slowLinkBreatherRequired ? "true" : "false",
            "audio_timeout_408_count": String(recentTimeout408Count),
            "audio_conflict_409_count": String(recentConflict409Count),
        ]
        if let bps = lastUploadBytesPerSec, bps.isFinite, bps >= 0 {
            summary["audio_last_throughput_kbps"] = String(Int((bps / 1024.0).rounded()))
        }
        if let oldestAge = ageSummary.oldestPendingAgeSec {
            summary["audio_oldest_pending_age_s"] = String(oldestAge)
        }
        if let newestAge = ageSummary.newestPendingAgeSec {
            summary["audio_newest_pending_age_s"] = String(newestAge)
        }
        if let lastUploadedAt {
            summary["audio_last_upload_age_s"] = String(max(0, Int(now.timeIntervalSince(lastUploadedAt).rounded())))
        }
        if let lastSyncedTranscriptsAt {
            summary["audio_last_sync_age_s"] = String(max(0, Int(now.timeIntervalSince(lastSyncedTranscriptsAt).rounded())))
        }
        return summary
    }

    func refreshCounts() async {
        if let counts = try? await archive.macAudioUploadCounts() {
            pendingCount = counts.pending
            uploadedCount = counts.uploaded
            failedCount = counts.failed
            permanentFailedCount = counts.permanentFailed
            if counts.pending == 0 && counts.failed == 0 {
                pendingUploadHint = false
            }
        }
    }

    /// Yields audio bulk upload bandwidth while a higher-priority interactive chat attachment or
    /// message upload is actively transmitting, bounded to 20s per pause so audio never starves.
    /// Returns true when the pass should stop; a held pass stops at once and is requested again later.
    private func waitForPriorityTransferYieldIfNeeded(deadline: ContinuousClock.Instant?) async -> Bool {
        if shouldHoldUploads() { return true }
        guard shouldYieldForPriorityTransfer() else { return false }
        let maxYieldDeadline = ContinuousClock.now.advanced(by: .seconds(20))
        while !Task.isCancelled && shouldYieldForPriorityTransfer() {
            if let deadline, Self.secondsRemaining(until: deadline) < 3.0 {
                return true
            }
            if ContinuousClock.now >= maxYieldDeadline {
                return false
            }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return true }
        }
        return Task.isCancelled
    }

    private func runSerializedUploadLoop(
        token: UUID,
        ownsBackgroundGrant: Bool,
        requestTimeout: TimeInterval,
        syncAfterUpload: Bool,
        backgroundDeadline: ContinuousClock.Instant? = nil
    ) async -> Error? {
        await refreshCounts()
        guard uploadTaskToken == token, !Task.isCancelled, !shouldHoldUploads() else { return nil }
        guard let client = speechStatusProvider()?.client else {
            if pendingCount > 0 || failedCount > 0 {
                // During normal foreground startup/resume, wait quietly for `onConnectionConfirmed`
                // instead of flashing a false "正在等待连接 Mac…" error string in Transcripts/Settings;
                // background delivery passes still return a transient error so BGProcessingTask reschedules.
                if !ownsBackgroundGrant {
                    return UploadError.transientDeliveryIncomplete("尚未连接 Mac")
                }
            }
            return nil
        }

        final class BGGrantBox: @unchecked Sendable {
            private let lock = NSLock()
            private var id: UIBackgroundTaskIdentifier = .invalid
            private var workTask: Task<Error?, Never>?

            func set(id: UIBackgroundTaskIdentifier, workTask: Task<Error?, Never>?) {
                lock.withLock {
                    self.id = id
                    self.workTask = workTask
                }
            }

            func takeID() -> UIBackgroundTaskIdentifier {
                lock.withLock {
                    let current = id
                    id = .invalid
                    workTask = nil
                    return current
                }
            }

            func endIfNeeded() {
                let (current, task) = lock.withLock { () -> (UIBackgroundTaskIdentifier, Task<Error?, Never>?) in
                    let c = id
                    id = .invalid
                    let t = workTask
                    workTask = nil
                    return (c, t)
                }
                task?.cancel()
                if current != .invalid {
                    Task { @MainActor in
                        UIApplication.shared.endBackgroundTask(current)
                    }
                }
            }
        }

        var grantBox: BGGrantBox?
        if ownsBackgroundGrant {
            let box = BGGrantBox()
            let bgID = UIApplication.shared.beginBackgroundTask(withName: "Upload audio chunks to Mac") {
                box.endIfNeeded()
            }
            box.set(id: bgID, workTask: uploadTask)
            grantBox = box
        }
        defer {
            if let current = grantBox?.takeID(), current != .invalid {
                UIApplication.shared.endBackgroundTask(current)
            }
        }

        isUploading = true
        defer {
            if self.uploadTaskToken == token {
                self.isUploading = false
                self.isBackfillingOlderAudio = false
            }
        }

        var uploadedAny = false
        var uploadedSpeechInPass = false
        var supportsVerifiedReceipts = true
        var firstBlockingError: Error?
        var lastIsolatedTimeoutError: Error?
        var inPassConsecutiveTimeouts = 0
        var reportedAuthError = false
        // Only tracks chunks that failed/were skipped in this pass; uploaded chunks already
        // leave `pendingMacAudioUploads`, and over-fetching by `failedInPass.count` prevents
        // an expired 3s retry backoff from prematurely ending the pass on slow DERP (`fetchLimit = 1`).
        var failedInPass = Set<UUID>()
        let allowMultiChunkBatches = ownsBackgroundGrant
        let effectiveTimeout: TimeInterval = ownsBackgroundGrant ? max(requestTimeout, 60) : requestTimeout

        while !Task.isCancelled {
            if await waitForPriorityTransferYieldIfNeeded(deadline: backgroundDeadline) {
                break
            }
            if let deadline = backgroundDeadline, Self.secondsRemaining(until: deadline) < (uploadedAny ? 2.5 : 3.0) {
                // Stop before disk read/transcode once remaining grant cannot fit even a fast chunk.
                break
            }
            let effectiveMaxChunks = allowMultiChunkBatches ? adaptiveMaxChunksPerBatch : 1
            let effectiveConcurrentBatches = allowMultiChunkBatches ? adaptiveMaxConcurrentBatches : 1
            let fetchLimit: Int
            if effectiveMaxChunks <= 1 {
                fetchLimit = 1
            } else {
                fetchLimit = min(
                    Self.maxFetchBatchLimit,
                    max(effectiveMaxChunks, effectiveMaxChunks * effectiveConcurrentBatches)
                )
            }
            // 3-lane priority: `pendingMacAudioUploads` orders speech/unknown (`speech_priority = 0`)
            // strictly ahead of likely-silent (`speech_priority = 1`), interleaving 2 newest : 1 oldest.
            // On slow background passes where speech already uploaded, exclude silent chunks so
            // remaining short OS seconds go straight to syncing those fresh transcripts.
            let includeSilent = !(backgroundDeadline != nil && slowLinkBreatherRequired && uploadedSpeechInPass)
            let preferOldest = (pendingCount + failedCount) > 1 && uploadsSinceOldestBackfill >= 2
            let queryLimit = min(128, fetchLimit + failedInPass.count)
            var usedOldestOrder = preferOldest
            guard var pending = try? await archive.pendingMacAudioUploads(
                limit: queryLimit, oldestFirst: preferOldest, includeSilent: includeSilent
            ) else { break }
            var batch = Array(pending.filter { !failedInPass.contains($0.chunkID) }.prefix(fetchLimit))
            if batch.isEmpty && preferOldest {
                usedOldestOrder = false
                pending = (try? await archive.pendingMacAudioUploads(
                    limit: queryLimit, oldestFirst: false, includeSilent: includeSilent
                )) ?? []
                batch = Array(pending.filter { !failedInPass.contains($0.chunkID) }.prefix(fetchLimit))
            }
            if batch.contains(where: { !$0.isLikelySilent }) {
                batch.removeAll(where: \.isLikelySilent)
            }
            if batch.isEmpty { break }
            var uploadedInIteration = 0

            // Prepare payloads (disk read + SHA-256 + >460 KB AAC transcode) off-MainActor in parallel.
            let preparedOutcomes = await Self.prepareBatchOffMainActor(chunks: batch)
            if Task.isCancelled { break }

            var readyItems: [ReadyUploadItem] = []
            readyItems.reserveCapacity(batch.count)
            for outcome in preparedOutcomes {
                switch outcome {
                case .ready(let chunk, let payload):
                    let meta = AudioChunkUploadMeta(
                        chunkId: chunk.chunkID.uuidString.lowercased(),
                        libraryId: archive.libraryInstanceID,
                        sessionId: chunk.sessionID,
                        deviceId: self.deviceID,
                        chunkSeq: chunk.chunkSeq,
                        recordedAt: chunk.recordedAt,
                        durationSec: chunk.durationSec,
                        timezoneOffset: chunk.timezoneOffset,
                        sourceKind: chunk.sourceKind,
                        codec: payload.codec,
                        sampleRate: payload.sampleRate,
                        sha256: payload.sha256
                    )
                    readyItems.append(ReadyUploadItem(chunk: chunk, payload: payload, meta: meta))
                case .failed(let chunk, let error):
                    failedInPass.insert(chunk.chunkID)
                    let kind = Self.classifyUploadError(error)
                    let displayMsg = Self.userFacingErrorMessage(for: error)
                    logger.warning("Failed preparing chunk \(chunk.chunkID.uuidString, privacy: .public) [\(String(describing: kind), privacy: .public)]: \(error.localizedDescription, privacy: .public)")
                    lastError = displayMsg
                    switch kind {
                    case .permanentChunkError:
                        try? await archive.markMacAudioChunkFailed(
                            chunkID: chunk.chunkID,
                            error: error.localizedDescription,
                            permanent: true
                        )
                        Self.removeCachedTranscodeIfPresent(for: chunk)
                    default:
                        try? await archive.markMacAudioChunkFailed(
                            chunkID: chunk.chunkID,
                            error: error.localizedDescription,
                            permanent: false
                        )
                        firstBlockingError = firstBlockingError ?? error
                    }
                }
            }

            let retryReceipts = await recoverReceipts(for: readyItems.filter { $0.chunk.isRetry }, client: client,
                                                   supported: &supportsVerifiedReceipts)
            if !retryReceipts.isEmpty {
                if readyItems.contains(where: { retryReceipts.contains($0.chunk.chunkID) && !$0.chunk.isLikelySilent }) {
                    uploadedSpeechInPass = true
                }
                readyItems.removeAll { retryReceipts.contains($0.chunk.chunkID) }
                uploadedAny = true
            }
            if Task.isCancelled { break }
            if readyItems.isEmpty {
                await refreshCounts()
                continue
            }
            if let newestRecordedAt = readyItems.map(\.chunk.recordedAt).max() {
                isBackfillingOlderAudio = readyItems.allSatisfy(\.chunk.isLikelySilent)
                    || Date().timeIntervalSince(newestRecordedAt) > 10 * 60
            }

            var hitTransportOutage = false
            var hitBackgroundDeadline = false
            var fallbackSingles: [ReadyUploadItem] = []

            if await waitForPriorityTransferYieldIfNeeded(deadline: backgroundDeadline) {
                break
            }

            if allowMultiChunkBatches && client.supportsLargePayloads && batchEndpointSupported != false && effectiveMaxChunks >= 2 && readyItems.count >= 2 {
                let allBatches = Self.packHTTPBatches(
                    readyItems,
                    maxChunks: effectiveMaxChunks,
                    maxBytes: adaptiveMaxBytesPerBatch
                )
                let maxInFlight = max(1, effectiveConcurrentBatches)
                let activeBatches = Array(allBatches.prefix(maxInFlight))
                let batchStart = Date()
                let batchResults = await Self.uploadHTTPBatchesConcurrently(
                    batches: activeBatches,
                    client: client,
                    timeout: effectiveTimeout,
                    maxConcurrency: maxInFlight
                )
                let batchElapsed = Date().timeIntervalSince(batchStart)
                if Task.isCancelled { break }

                var verifiedReceipts: [(chunkID: UUID, remoteSHA256: String, remoteSourceID: String)] = []
                var transcodeCleanupChunks: [PendingMacAudioChunk] = []
                var succeededBatchBytes = 0

                for (groupItems, result) in batchResults {
                    switch result {
                    case .success(let response):
                        batchEndpointSupported = true
                        succeededBatchBytes += groupItems.reduce(0) { $0 + $1.payload.data.count }
                        var byID: [String: AudioChunkBatchItemResult] = [:]
                        byID.reserveCapacity(response.results.count)
                        for r in response.results {
                            byID[r.chunkId.lowercased()] = r
                        }
                        for item in groupItems {
                            let expectedID = item.chunk.chunkID.uuidString.lowercased()
                            guard let r = byID[expectedID] else {
                                failedInPass.insert(item.chunk.chunkID)
                                let mismatch = UploadError.receiptIntegrityMismatch(
                                    expectedChunkID: expectedID,
                                    expectedSHA: item.payload.sha256
                                )
                                lastError = mismatch.localizedDescription
                                try? await archive.markMacAudioChunkFailed(
                                    chunkID: item.chunk.chunkID,
                                    error: mismatch.localizedDescription,
                                    permanent: false
                                )
                                firstBlockingError = firstBlockingError ?? mismatch
                                continue
                            }
                            if r.accepted {
                                guard r.chunkId.lowercased() == expectedID,
                                      let rSHA = r.sha256,
                                      rSHA.lowercased() == item.payload.sha256.lowercased(),
                                      let sourceID = r.sourceId, item.matchesReceiptSourceID(sourceID) else {
                                    failedInPass.insert(item.chunk.chunkID)
                                    let mismatch = UploadError.receiptIntegrityMismatch(
                                        expectedChunkID: expectedID,
                                        expectedSHA: item.payload.sha256
                                    )
                                    lastError = mismatch.localizedDescription
                                    try? await archive.markMacAudioChunkFailed(
                                        chunkID: item.chunk.chunkID,
                                        error: mismatch.localizedDescription,
                                        permanent: false
                                    )
                                    firstBlockingError = firstBlockingError ?? mismatch
                                    continue
                                }
                                verifiedReceipts.append((chunkID: item.chunk.chunkID, remoteSHA256: rSHA, remoteSourceID: sourceID))
                                transcodeCleanupChunks.append(item.chunk)
                            } else {
                                failedInPass.insert(item.chunk.chunkID)
                                let itemErr = AgentClientError.http(
                                    status: r.status ?? 400,
                                    code: nil,
                                    message: r.error ?? "Chunk rejected",
                                    retryAfter: nil
                                )
                                let kind = Self.classifyUploadError(itemErr)
                                if kind == .permanentChunkError {
                                    try? await archive.markMacAudioChunkFailed(
                                        chunkID: item.chunk.chunkID,
                                        error: r.error ?? itemErr.localizedDescription,
                                        permanent: true
                                    )
                                    Self.removeCachedTranscodeIfPresent(for: item.chunk)
                                } else {
                                    lastError = Self.userFacingErrorMessage(for: itemErr)
                                    try? await archive.markMacAudioChunkFailed(
                                        chunkID: item.chunk.chunkID,
                                        error: r.error ?? itemErr.localizedDescription,
                                        permanent: false
                                    )
                                    firstBlockingError = firstBlockingError ?? itemErr
                                }
                            }
                        }

                    case .failure(let error):
                        if Task.isCancelled { break }
                        if Self.shouldFallbackFromBatchEndpoint(error) {
                            logger.info("Mac batch upload endpoint unsupported; falling back to single-chunk upload")
                            batchEndpointSupported = false
                            fallbackSingles.append(contentsOf: groupItems)
                            continue
                        }
                        if case AgentClientError.http(413, _, _, _) = error {
                            downshiftAfterTransportFailure()
                            fallbackSingles.append(contentsOf: groupItems)
                            continue
                        }
                        let kind = Self.classifyUploadError(error)
                        let displayMsg = Self.userFacingErrorMessage(for: error)
                        logger.warning("Failed uploading audio batch (\(groupItems.count) chunks) [\(String(describing: kind), privacy: .public)]: \(error.localizedDescription, privacy: .public)")
                        lastError = displayMsg
                        switch kind {
                        case .unauthorized:
                            for item in groupItems {
                                try? await archive.markMacAudioChunkFailed(
                                    chunkID: item.chunk.chunkID,
                                    error: error.localizedDescription,
                                    permanent: false,
                                    retryDelay: 60
                                )
                            }
                            if !reportedAuthError {
                                reportedAuthError = true
                                onAuthenticationRequired(error)
                            }
                            firstBlockingError = firstBlockingError ?? error
                            hitTransportOutage = true
                        case .transportOutage:
                            let timedOut = Self.isTimeoutError(error)
                            if timedOut {
                                recentTimeout408Count += 1
                                inPassConsecutiveTimeouts += 1
                                lastIsolatedTimeoutError = error
                            }
                            downshiftAfterTransportFailure(batchTimedOut: timedOut)
                            // If a multi-chunk batch timed out (common on slow DERP links), immediately fall back
                            // to serial single-chunk upload WITHOUT prematurely calling onLinkFailure/tearing down
                            // the tunnel; `inPassConsecutiveTimeouts` is now >= 1 so one subsequent serial timeout escalates.
                            if timedOut && groupItems.count > 1 && ownsBackgroundGrant {
                                let recovered = await recoverReceipts(for: groupItems, client: client, supported: &supportsVerifiedReceipts)
                                if !recovered.isEmpty {
                                    uploadedAny = true
                                    uploadedInIteration += recovered.count
                                    if groupItems.contains(where: { recovered.contains($0.chunk.chunkID) && !$0.chunk.isLikelySilent }) {
                                        uploadedSpeechInPass = true
                                    }
                                    if recovered.count == groupItems.count {
                                        inPassConsecutiveTimeouts = 0
                                        if firstBlockingError == nil { lastError = nil }
                                    }
                                }
                                fallbackSingles.append(contentsOf: groupItems.filter { !recovered.contains($0.chunk.chunkID) })
                            } else {
                                if !hitTransportOutage {
                                    onLinkFailure(error)
                                }
                                let delay = nextTransportRetryDelay()
                                for item in groupItems {
                                    failedInPass.insert(item.chunk.chunkID)
                                    try? await archive.markMacAudioChunkFailed(
                                        chunkID: item.chunk.chunkID,
                                        error: displayMsg,
                                        permanent: false,
                                        retryDelay: delay
                                    )
                                }
                                firstBlockingError = firstBlockingError ?? error
                                hitTransportOutage = true
                            }
                        default:
                            // Isolate per-chunk by retrying each chunk individually.
                            fallbackSingles.append(contentsOf: groupItems)
                        }
                    }
                }

                if !verifiedReceipts.isEmpty {
                    do {
                        try await archive.markMacAudioChunksUploaded(verifiedReceipts)
                        for chunk in transcodeCleanupChunks {
                            Self.removeCachedTranscodeIfPresent(for: chunk)
                        }
                        if !hitTransportOutage && firstBlockingError == nil && fallbackSingles.isEmpty {
                            recordSuccessfulTransfer(
                                bytes: succeededBatchBytes,
                                elapsedSeconds: batchElapsed,
                                fromBatch: true,
                                batchChunkCount: verifiedReceipts.count
                            )
                            consecutiveTransportOutages = 0
                            inPassConsecutiveTimeouts = 0
                            lastError = nil
                        }
                        lastUploadedAt = Date()
                        uploadedAny = true
                        if transcodeCleanupChunks.contains(where: { !$0.isLikelySilent }) {
                            uploadedSpeechInPass = true
                        }
                        uploadedInIteration += verifiedReceipts.count
                    } catch {
                        firstBlockingError = firstBlockingError ?? error
                        hitTransportOutage = true
                    }
                }
            } else {
                fallbackSingles = readyItems
            }

            if !fallbackSingles.isEmpty && !hitTransportOutage && !Task.isCancelled {
                // Read live `adaptiveMaxConcurrentSingles` AFTER any batch timeout downshift above
                // so a timed-out multi-chunk batch immediately falls back to serial 1-by-1 uploads.
                let currentConcurrentSingles = allowMultiChunkBatches ? adaptiveMaxConcurrentSingles : 1
                if currentConcurrentSingles <= 1 || fallbackSingles.count == 1 {
                    // Serial single-chunk mode: persist & refresh UI after every single chunk and abort
                    // immediately on the first transport outage without hammering a congested/dead link.
                    for (idx, item) in fallbackSingles.enumerated() {
                        if Task.isCancelled { break }
                        if await waitForPriorityTransferYieldIfNeeded(deadline: backgroundDeadline) {
                            if backgroundDeadline != nil { hitBackgroundDeadline = true }
                            break
                        }
                        var chunkTimeout = effectiveTimeout
                        if let deadline = backgroundDeadline {
                            let remaining = Self.secondsRemaining(until: deadline)
                            if !Self.canFitNextBackgroundUpload(
                                chunkBytes: item.payload.data.count,
                                measuredBytesPerSec: lastUploadBytesPerSec,
                                remainingSeconds: remaining,
                                uploadedAny: uploadedAny
                            ) {
                                // Stop cleanly before PhoneContextDelivery expires and resets the socket into HTTP 408.
                                hitBackgroundDeadline = true
                                break
                            }
                            chunkTimeout = min(effectiveTimeout, max(3.0, remaining + 1.0))
                        }
                        let singleStart = Date()
                        do {
                            let receipt = try await client.uploadAudioChunk(
                                meta: item.meta,
                                audioData: item.payload.data,
                                timeout: chunkTimeout
                            )
                            let singleElapsed = Date().timeIntervalSince(singleStart)
                            let expectedChunkID = item.chunk.chunkID.uuidString.lowercased()
                            guard receipt.accepted,
                                  receipt.chunkId.lowercased() == expectedChunkID,
                                  item.matchesReceiptSourceID(receipt.sourceId),
                                  receipt.sha256.lowercased() == item.payload.sha256.lowercased() else {
                                let mismatch = UploadError.receiptIntegrityMismatch(
                                    expectedChunkID: expectedChunkID,
                                    expectedSHA: item.payload.sha256
                                )
                                failedInPass.insert(item.chunk.chunkID)
                                lastError = mismatch.localizedDescription
                                try? await archive.markMacAudioChunkFailed(
                                    chunkID: item.chunk.chunkID,
                                    error: mismatch.localizedDescription,
                                    permanent: false
                                )
                                firstBlockingError = firstBlockingError ?? mismatch
                                continue
                            }
                            try await archive.markMacAudioChunkUploaded(
                                chunkID: item.chunk.chunkID,
                                remoteSHA256: receipt.sha256,
                                remoteSourceID: receipt.sourceId
                            )
                            Self.removeCachedTranscodeIfPresent(for: item.chunk)
                            recordSuccessfulTransfer(bytes: item.payload.data.count, elapsedSeconds: singleElapsed)
                            consecutiveTransportOutages = 0
                            inPassConsecutiveTimeouts = 0
                            lastUploadedAt = Date()
                            if firstBlockingError == nil {
                                lastError = nil
                            }
                            uploadedAny = true
                            if !item.chunk.isLikelySilent {
                                uploadedSpeechInPass = true
                            }
                            uploadedInIteration += 1
                            await refreshCounts()
                            if slowLinkBreatherRequired && idx + 1 < fallbackSingles.count && !Task.isCancelled {
                                try? await Task.sleep(for: .milliseconds(150))
                            }
                        } catch {
                            if Task.isCancelled { break }
                            failedInPass.insert(item.chunk.chunkID)
                            _ = await handleSingleChunkFailure(
                                item: item,
                                error: error,
                                reportedAuthError: &reportedAuthError,
                                firstBlockingError: &firstBlockingError,
                                lastIsolatedTimeoutError: &lastIsolatedTimeoutError,
                                inPassConsecutiveTimeouts: &inPassConsecutiveTimeouts,
                                hitTransportOutage: &hitTransportOutage,
                                allowBreatherSleep: true,
                                backgroundDeadline: backgroundDeadline
                            )
                            if hitTransportOutage { break }
                        }
                    }
                } else {
                    let singlesStart = Date()
                    let singleResults = await Self.uploadSingleChunksConcurrently(
                        items: fallbackSingles,
                        client: client,
                        timeout: effectiveTimeout,
                        maxConcurrency: currentConcurrentSingles
                    )
                    let singlesElapsed = Date().timeIntervalSince(singlesStart)
                    if Task.isCancelled { break }

                    var verifiedReceipts: [(chunkID: UUID, remoteSHA256: String, remoteSourceID: String)] = []
                    var transcodeCleanupChunks: [PendingMacAudioChunk] = []
                    var succeededBytes = 0
                    var sawTimeoutInWave = false

                    for (item, result) in singleResults {
                        switch result {
                        case .success(let receipt):
                            let expectedChunkID = item.chunk.chunkID.uuidString.lowercased()
                            guard receipt.accepted,
                                  receipt.chunkId.lowercased() == expectedChunkID,
                                  item.matchesReceiptSourceID(receipt.sourceId),
                                  receipt.sha256.lowercased() == item.payload.sha256.lowercased() else {
                                failedInPass.insert(item.chunk.chunkID)
                                let mismatch = UploadError.receiptIntegrityMismatch(
                                    expectedChunkID: expectedChunkID,
                                    expectedSHA: item.payload.sha256
                                )
                                lastError = mismatch.localizedDescription
                                try? await archive.markMacAudioChunkFailed(
                                    chunkID: item.chunk.chunkID,
                                    error: mismatch.localizedDescription,
                                    permanent: false
                                )
                                firstBlockingError = firstBlockingError ?? mismatch
                                continue
                            }
                            succeededBytes += item.payload.data.count
                            verifiedReceipts.append((chunkID: item.chunk.chunkID, remoteSHA256: receipt.sha256, remoteSourceID: receipt.sourceId))
                            transcodeCleanupChunks.append(item.chunk)

                        case .failure(let error):
                            if Task.isCancelled { break }
                            failedInPass.insert(item.chunk.chunkID)
                            let timedOut = await handleSingleChunkFailure(
                                item: item,
                                error: error,
                                reportedAuthError: &reportedAuthError,
                                firstBlockingError: &firstBlockingError,
                                lastIsolatedTimeoutError: &lastIsolatedTimeoutError,
                                inPassConsecutiveTimeouts: &inPassConsecutiveTimeouts,
                                hitTransportOutage: &hitTransportOutage,
                                allowBreatherSleep: false,
                                backgroundDeadline: backgroundDeadline
                            )
                            if timedOut { sawTimeoutInWave = true }
                        }
                    }

                    if !verifiedReceipts.isEmpty {
                        do {
                            try await archive.markMacAudioChunksUploaded(verifiedReceipts)
                            for chunk in transcodeCleanupChunks {
                                Self.removeCachedTranscodeIfPresent(for: chunk)
                            }
                            // Never undo a partial-wave timeout downshift or clear timeout streak if any chunk in this wave timed out.
                            if !hitTransportOutage && firstBlockingError == nil && !sawTimeoutInWave {
                                recordSuccessfulTransfer(bytes: succeededBytes, elapsedSeconds: singlesElapsed)
                                consecutiveTransportOutages = 0
                                inPassConsecutiveTimeouts = 0
                                lastError = nil
                            }
                            lastUploadedAt = Date()
                            uploadedAny = true
                            if transcodeCleanupChunks.contains(where: { !$0.isLikelySilent }) {
                                uploadedSpeechInPass = true
                            }
                            uploadedInIteration += verifiedReceipts.count
                        } catch {
                            firstBlockingError = firstBlockingError ?? error
                            hitTransportOutage = true
                        }
                    }
                }
            }

            if uploadedInIteration > 0 {
                uploadsSinceOldestBackfill = usedOldestOrder ? 0 : (uploadsSinceOldestBackfill + uploadedInIteration)
            }
            await refreshCounts()
            if hitTransportOutage || hitBackgroundDeadline { break }
            if slowLinkBreatherRequired && (pendingCount > 0 || failedCount > 0) && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
            }
        }

        if uploadTaskToken == token && !Task.isCancelled {
            await refreshCounts()
            if pendingCount == 0 && failedCount == 0 && firstBlockingError == nil {
                lastError = nil
            }
            if syncAfterUpload && uploadedAny && !Task.isCancelled {
                await syncRemoteTranscriptsFromMac()
            }
        }
        if firstBlockingError == nil && !uploadedAny, let isolated = lastIsolatedTimeoutError {
            return isolated
        }
        return firstBlockingError
    }

    /// Unified single-chunk upload failure handler for both serial and concurrent modes.
    /// Returns `true` when the failure was a timeout/408 (used by concurrent waves to avoid
    /// undoing downshift on partial success).
    private func handleSingleChunkFailure(
        item: ReadyUploadItem,
        error: Error,
        reportedAuthError: inout Bool,
        firstBlockingError: inout Error?,
        lastIsolatedTimeoutError: inout Error?,
        inPassConsecutiveTimeouts: inout Int,
        hitTransportOutage: inout Bool,
        allowBreatherSleep: Bool,
        backgroundDeadline: ContinuousClock.Instant?
    ) async -> Bool {
        let kind = Self.classifyUploadError(error)
        let displayMsg = Self.userFacingErrorMessage(for: error)
        logger.warning("Failed uploading chunk \(item.chunk.chunkID.uuidString, privacy: .public) [\(String(describing: kind), privacy: .public)]: \(error.localizedDescription, privacy: .public)")
        lastError = displayMsg
        switch kind {
        case .unauthorized:
            try? await archive.markMacAudioChunkFailed(
                chunkID: item.chunk.chunkID,
                error: error.localizedDescription,
                permanent: false,
                retryDelay: 60
            )
            if !reportedAuthError {
                reportedAuthError = true
                onAuthenticationRequired(error)
            }
            firstBlockingError = firstBlockingError ?? error
            hitTransportOutage = true
            return false
        case .permanentChunkError:
            try? await archive.markMacAudioChunkFailed(
                chunkID: item.chunk.chunkID,
                error: error.localizedDescription,
                permanent: true
            )
            Self.removeCachedTranscodeIfPresent(for: item.chunk)
            return false
        case .transientChunkError:
            try? await archive.markMacAudioChunkFailed(
                chunkID: item.chunk.chunkID,
                error: error.localizedDescription,
                permanent: false
            )
            firstBlockingError = firstBlockingError ?? error
            return false
        case .transportOutage:
            let timedOut = Self.isTimeoutError(error)
            downshiftAfterTransportFailure()
            let delay = nextTransportRetryDelay()
            try? await archive.markMacAudioChunkFailed(
                chunkID: item.chunk.chunkID,
                error: displayMsg,
                permanent: false,
                retryDelay: delay
            )
            if timedOut {
                recentTimeout408Count += 1
                inPassConsecutiveTimeouts += 1
                lastIsolatedTimeoutError = error
                if inPassConsecutiveTimeouts >= 2 {
                    if !hitTransportOutage {
                        onLinkFailure(error)
                    }
                    firstBlockingError = firstBlockingError ?? error
                    hitTransportOutage = true
                } else if allowBreatherSleep && !Task.isCancelled {
                    // Isolated single 408/timeout on a slow DERP link: downshift to serial,
                    // park just this chunk briefly, take a short breather, and keep draining
                    // the remaining queue without spooking PhoneMacConnectionManager into a reconnect.
                    let canSleep = backgroundDeadline.map { Self.secondsRemaining(until: $0) >= 4.0 } ?? true
                    if canSleep {
                        try? await Task.sleep(for: .milliseconds(800))
                    }
                }
                return true
            }
            if !hitTransportOutage {
                onLinkFailure(error)
            }
            firstBlockingError = firstBlockingError ?? error
            hitTransportOutage = true
            return false
        }
    }

    /// Only disk-verified receipts can replace an upload. Older peers return ordinary status entries.
    private func recoverReceipts(for items: [ReadyUploadItem], client: AgentClient, supported: inout Bool) async -> Set<UUID> {
        guard supported, !items.isEmpty, !Task.isCancelled else { return [] }
        do {
            let statuses = try await client.audioChunkBatchStatus(chunkIDs: items.map(\.meta.chunkId), verifyFiles: true)
            try Task.checkCancellation()
            guard statuses.filesVerified == true else {
                supported = false
                return []
            }
            let receipts = items.compactMap { item -> (chunkID: UUID, remoteSHA256: String, remoteSourceID: String)? in
                guard let entry = statuses.statuses[item.meta.chunkId], entry.uploaded,
                      let sha = entry.sha256, sha.lowercased() == item.payload.sha256.lowercased(),
                      let source = entry.verifiedSourceId, item.matchesReceiptSourceID(source)
                else { return nil }
                return (item.chunk.chunkID, sha, source)
            }
            try await archive.markMacAudioChunksUploaded(receipts)
            let recovered = Set(receipts.map(\.chunkID))
            for item in items where recovered.contains(item.chunk.chunkID) {
                Self.removeCachedTranscodeIfPresent(for: item.chunk)
            }
            if !recovered.isEmpty { lastUploadedAt = Date() }
            return recovered
        } catch {
            // A receipt check is optional. The normal idempotent upload still handles repair and authentication.
            return []
        }
    }

    private func nextTransportRetryDelay() -> TimeInterval {
        let step = min(3, consecutiveTransportOutages)
        consecutiveTransportOutages += 1
        return min(20.0, 3.0 * pow(2.0, Double(step)))
    }

    private static func isTimeoutError(_ error: Error) -> Bool {
        AgentTransportFailure.isTimeout(error)
    }

    private static func shouldFallbackFromBatchEndpoint(_ error: Error) -> Bool {
        if case AgentClientError.http(404, _, _, _) = error {
            return true
        }
        if error is DecodingError {
            return true
        }
        return false
    }

    private static func userFacingErrorMessage(for error: Error) -> String {
        if AgentTransportFailure.isSocketOrLinkFailure(error) {
            return String(localized: "与 Mac 连接波动，正在自动重连…")
        }
        if case let relayError as RelayError = error {
            switch relayError {
            case .unavailable, .protocolFailure:
                return String(localized: "与 Mac 中继连接波动，正在自动重连…")
            case .authentication, .invalidConfiguration:
                return String(localized: "Mac 连接凭据已失效，请重新连接。")
            case .requestTooLarge:
                return String(localized: "单段音频超出中继上限。")
            }
        }
        if case AgentClientError.http(let status, _, _, _) = error {
            if status == 401 || status == 403 {
                return String(localized: "Mac 连接凭据已失效，请重新连接。")
            }
            if status == 408 || status == 429 || (500...599).contains(status) {
                return String(localized: "Mac 暂时繁忙，正在自动重试…")
            }
        }
        return error.localizedDescription
    }

    private enum PreparedChunkOutcome: Sendable {
        case ready(PendingMacAudioChunk, PreparedWirePayload)
        case failed(PendingMacAudioChunk, Error)
    }

    private nonisolated static func prepareBatchOffMainActor(chunks: [PendingMacAudioChunk]) async -> [PreparedChunkOutcome] {
        guard !chunks.isEmpty else { return [] }
        return await withTaskGroup(of: (Int, PreparedChunkOutcome).self) { group in
            var results = Array<PreparedChunkOutcome?>(repeating: nil, count: chunks.count)
            var nextIdx = 0
            let limit = min(maxConcurrentPrepares, chunks.count)
            for _ in 0..<limit {
                let idx = nextIdx
                let chunk = chunks[idx]
                nextIdx += 1
                group.addTask(priority: .utility) {
                    do {
                        let prepared = try await Self.prepareWirePayload(for: chunk)
                        return (idx, .ready(chunk, prepared))
                    } catch {
                        return (idx, .failed(chunk, error))
                    }
                }
            }
            while let (idx, outcome) = await group.next() {
                results[idx] = outcome
                if nextIdx < chunks.count && !Task.isCancelled {
                    let i = nextIdx
                    let chunk = chunks[i]
                    nextIdx += 1
                    group.addTask(priority: .utility) {
                        do {
                            let prepared = try await Self.prepareWirePayload(for: chunk)
                            return (i, .ready(chunk, prepared))
                        } catch {
                            return (i, .failed(chunk, error))
                        }
                    }
                }
            }
            return results.compactMap { $0 }
        }
    }

    private struct ReadyUploadItem: Sendable {
        let chunk: PendingMacAudioChunk
        let payload: PreparedWirePayload
        let meta: AudioChunkUploadMeta

        func matchesReceiptSourceID(_ remoteSourceID: String) -> Bool {
            let parts = remoteSourceID.lowercased().split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            return parts.count == 2 && UUID(uuidString: String(parts[0])) != nil && parts[1] == meta.sessionId.lowercased()
        }
    }

    private nonisolated static func packHTTPBatches(
        _ items: [ReadyUploadItem],
        maxChunks: Int,
        maxBytes: Int
    ) -> [[ReadyUploadItem]] {
        let chunkCap = max(1, maxChunks)
        let byteCap = max(1, maxBytes)
        var batches: [[ReadyUploadItem]] = []
        var current: [ReadyUploadItem] = []
        var currentBytes = 0
        for item in items {
            let sz = item.payload.data.count
            if !current.isEmpty && (current.count >= chunkCap || currentBytes + sz > byteCap) {
                batches.append(current)
                current = []
                currentBytes = 0
            }
            current.append(item)
            currentBytes += sz
        }
        if !current.isEmpty {
            batches.append(current)
        }
        return batches
    }

    private nonisolated static func uploadHTTPBatchesConcurrently(
        batches: [[ReadyUploadItem]],
        client: AgentClient,
        timeout: TimeInterval,
        maxConcurrency: Int
    ) async -> [([ReadyUploadItem], Result<AudioChunkBatchUploadResponse, Error>)] {
        if batches.count == 1 {
            let group = batches[0]
            do {
                let wire = group.map { (meta: $0.meta, audioData: $0.payload.data) }
                let resp = try await client.uploadAudioChunksBatch(items: wire, timeout: timeout)
                return [(group, .success(resp))]
            } catch {
                return [(group, .failure(error))]
            }
        }
        return await withTaskGroup(of: (Int, Result<AudioChunkBatchUploadResponse, Error>).self) { group in
            var results = Array<Result<AudioChunkBatchUploadResponse, Error>?>(repeating: nil, count: batches.count)
            var nextIdx = 0
            let limit = min(max(1, maxConcurrency), batches.count)
            for _ in 0..<limit {
                let idx = nextIdx
                let wire = batches[idx].map { (meta: $0.meta, audioData: $0.payload.data) }
                nextIdx += 1
                group.addTask {
                    do {
                        return (idx, .success(try await client.uploadAudioChunksBatch(items: wire, timeout: timeout)))
                    } catch {
                        return (idx, .failure(error))
                    }
                }
            }
            while let (idx, outcome) = await group.next() {
                results[idx] = outcome
                if nextIdx < batches.count && !Task.isCancelled {
                    let i = nextIdx
                    let wire = batches[i].map { (meta: $0.meta, audioData: $0.payload.data) }
                    nextIdx += 1
                    group.addTask {
                        do {
                            return (i, .success(try await client.uploadAudioChunksBatch(items: wire, timeout: timeout)))
                        } catch {
                            return (i, .failure(error))
                        }
                    }
                }
            }
            return zip(batches, results).compactMap { b, r in r.map { (b, $0) } }
        }
    }

    private nonisolated static func uploadSingleChunksConcurrently(
        items: [ReadyUploadItem],
        client: AgentClient,
        timeout: TimeInterval,
        maxConcurrency: Int
    ) async -> [(ReadyUploadItem, Result<AudioChunkUploadReceipt, Error>)] {
        if items.count == 1 {
            let item = items[0]
            do {
                let receipt = try await client.uploadAudioChunk(meta: item.meta, audioData: item.payload.data, timeout: timeout)
                return [(item, .success(receipt))]
            } catch {
                return [(item, .failure(error))]
            }
        }
        return await withTaskGroup(of: (Int, Result<AudioChunkUploadReceipt, Error>).self) { group in
            var results = Array<Result<AudioChunkUploadReceipt, Error>?>(repeating: nil, count: items.count)
            var nextIdx = 0
            let limit = min(max(1, maxConcurrency), items.count)
            for _ in 0..<limit {
                let idx = nextIdx
                let item = items[idx]
                nextIdx += 1
                group.addTask {
                    do {
                        return (idx, .success(try await client.uploadAudioChunk(meta: item.meta, audioData: item.payload.data, timeout: timeout)))
                    } catch {
                        return (idx, .failure(error))
                    }
                }
            }
            while let (idx, outcome) = await group.next() {
                results[idx] = outcome
                if nextIdx < items.count && !Task.isCancelled {
                    let i = nextIdx
                    let item = items[i]
                    nextIdx += 1
                    group.addTask {
                        do {
                            return (i, .success(try await client.uploadAudioChunk(meta: item.meta, audioData: item.payload.data, timeout: timeout)))
                        } catch {
                            return (i, .failure(error))
                        }
                    }
                }
            }
            return zip(items, results).compactMap { item, r in r.map { (item, $0) } }
        }
    }

    private enum UploadFailureClass {
        case unauthorized
        case permanentChunkError
        case transientChunkError
        case transportOutage
    }

    private static func classifyUploadError(_ error: Error) -> UploadFailureClass {
        if case let relayError as RelayError = error {
            switch relayError {
            case .authentication, .invalidConfiguration:
                return .unauthorized
            case .requestTooLarge:
                return .permanentChunkError
            case .unavailable, .protocolFailure:
                return .transportOutage
            }
        }
        if case AgentClientError.http(let status, _, let message, _) = error {
            switch status {
            case 401, 403:
                return .unauthorized
            case 400:
                // Transient in-transit SHA mismatch is retryable; structural validation errors are permanent.
                let msg = (message ?? "").lowercased()
                if msg.contains("sha-256 mismatch") {
                    return .transientChunkError
                }
                return .permanentChunkError
            case 404, 413, 415, 422:
                return .permanentChunkError
            case 408, 429, 500...599:
                return .transportOutage
            default:
                return .transientChunkError
            }
        }
        if case UploadError.corruptedLocalAudio = error {
            return .permanentChunkError
        }
        if case UploadError.receiptIntegrityMismatch = error {
            return .transientChunkError
        }
        if case UploadError.transcodeFailed = error {
            return .transientChunkError
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain &&
            (nsError.code == NSFileReadNoSuchFileError || nsError.code == NSFileNoSuchFileError) {
            return .permanentChunkError
        }
        return .transportOutage
    }

    private struct PreparedWirePayload: Sendable {
        let data: Data
        let sha256: String
        let codec: String
        let sampleRate: Int
    }

    private nonisolated static func cachedTranscodeURL(for chunk: PendingMacAudioChunk) -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("MoMoRelayAACCache", isDirectory: true)
        return dir.appendingPathComponent("\(chunk.chunkID.uuidString.lowercased())_\(chunk.audioSHA256.prefix(16)).m4a")
    }

    private nonisolated static func removeCachedTranscodeIfPresent(for chunk: PendingMacAudioChunk) {
        try? FileManager.default.removeItem(at: cachedTranscodeURL(for: chunk))
    }

    /// Reads local audio chunk, strictly verifies its bytes against immutable `chunk.audioSHA256`,
    /// and transcodes oversized chunks (> 460 KB) into a deterministically cached 16 kHz mono AAC
    /// file so uploads fit below Relay's 512 KB cap and retries remain bit-identical across attempts.
    private nonisolated static func prepareWirePayload(for chunk: PendingMacAudioChunk) async throws -> PreparedWirePayload {
        let rawData = try Data(contentsOf: chunk.audioURL, options: .mappedIfSafe)
        let localSHA = ContentHash.sha256(rawData)
        let expectedLocalSHA = chunk.audioSHA256.lowercased()
        guard expectedLocalSHA.isEmpty || localSHA == expectedLocalSHA else {
            throw UploadError.corruptedLocalAudio(expectedSHA: expectedLocalSHA, actualSHA: localSHA)
        }

        if rawData.count > relaySafeMaxBytes {
            let cacheURL = cachedTranscodeURL(for: chunk)
            if let existing = try? Data(contentsOf: cacheURL),
               !existing.isEmpty,
               existing.count <= relayHardCapBytes {
                let sha = ContentHash.sha256(existing)
                return PreparedWirePayload(data: existing, sha256: sha, codec: "aac", sampleRate: 16_000)
            }
            let transcoded = try await transcodeToRelaySafeAAC(sourceURL: chunk.audioURL, cacheURL: cacheURL)
            guard !transcoded.isEmpty, transcoded.count <= relayHardCapBytes else {
                try? FileManager.default.removeItem(at: cacheURL)
                throw UploadError.transcodeFailed("转码产物大小超限 (\(transcoded.count) bytes)")
            }
            let sha = ContentHash.sha256(transcoded)
            return PreparedWirePayload(data: transcoded, sha256: sha, codec: "aac", sampleRate: 16_000)
        }

        return PreparedWirePayload(data: rawData, sha256: localSHA, codec: chunk.codec, sampleRate: chunk.sampleRate)
    }

    /// Transcodes an imported voiceprint audio file into a Relay-safe 16 kHz mono AAC clip
    /// capped at `maxDurationSeconds` (default 60s -> ~180 KB, safely under Relay's 512 KB cap).
    nonisolated static func transcodeVoiceprintClipToRelaySafeAAC(
        sourceURL: URL,
        maxDurationSeconds: Double = 60.0
    ) async throws -> Data {
        let tmpCache = FileManager.default.temporaryDirectory
            .appendingPathComponent("vp-import-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: tmpCache) }
        return try await transcodeToRelaySafeAAC(
            sourceURL: sourceURL,
            cacheURL: tmpCache,
            maxDurationSeconds: maxDurationSeconds
        )
    }

    private nonisolated static func transcodeToRelaySafeAAC(
        sourceURL: URL,
        cacheURL: URL,
        maxDurationSeconds: Double? = nil
    ) async throws -> Data {
        try await Task.detached(priority: .utility) {
            let inputFile = try AVAudioFile(forReading: sourceURL)
            let inputFormat = inputFile.processingFormat
            let maxInputFrames: AVAudioFramePosition
            if let maxDurationSeconds, maxDurationSeconds > 0 {
                maxInputFrames = min(inputFile.length, AVAudioFramePosition(maxDurationSeconds * inputFormat.sampleRate))
            } else {
                maxInputFrames = inputFile.length
            }
            guard let targetPCM = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 16_000,
                channels: 1,
                interleaved: false
            ) else {
                throw UploadError.transcodeFailed("无法创建 16 kHz PCM 格式")
            }

            let cacheDir = cacheURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            let tmpURL = cacheDir.appendingPathComponent(".tmp-\(UUID().uuidString).m4a")
            defer { try? FileManager.default.removeItem(at: tmpURL) }

            let aacSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 24_000,
            ]
            do {
                let outputFile = try AVAudioFile(
                    forWriting: tmpURL,
                    settings: aacSettings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
                let needsConvert = inputFormat.sampleRate != targetPCM.sampleRate
                    || inputFormat.channelCount != targetPCM.channelCount
                    || inputFormat.commonFormat != targetPCM.commonFormat
                let converter: AVAudioConverter?
                if needsConvert {
                    guard let conv = AVAudioConverter(from: inputFormat, to: targetPCM) else {
                        throw UploadError.transcodeFailed("不支持的音频格式转换")
                    }
                    converter = conv
                } else {
                    converter = nil
                }

                let readCapacity: AVAudioFrameCount = 16_384
                guard let readBuf = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: readCapacity) else {
                    throw UploadError.transcodeFailed("无法分配音频读缓冲")
                }

                if let converter {
                    let ratio = targetPCM.sampleRate / max(1.0, inputFormat.sampleRate)
                    let outCapacity = AVAudioFrameCount(ceil(Double(readCapacity) * ratio)) + 2048
                    guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetPCM, frameCapacity: outCapacity) else {
                        throw UploadError.transcodeFailed("无法分配音频写缓冲")
                    }
                    var reachedEOF = false
                    var readErr: Error?
                    while true {
                        outBuf.frameLength = 0
                        var convertErr: NSError?
                        let status = converter.convert(to: outBuf, error: &convertErr) { _, outStatus in
                            if reachedEOF {
                                outStatus.pointee = .endOfStream
                                return nil
                            }
                            let remaining = maxInputFrames - inputFile.framePosition
                            if remaining <= 0 {
                                reachedEOF = true
                                outStatus.pointee = .endOfStream
                                return nil
                            }
                            readBuf.frameLength = 0
                            do {
                                let toRead = AVAudioFrameCount(min(AVAudioFramePosition(readCapacity), remaining))
                                try inputFile.read(into: readBuf, frameCount: toRead)
                                if readBuf.frameLength == 0 {
                                    reachedEOF = true
                                    outStatus.pointee = .endOfStream
                                    return nil
                                }
                                outStatus.pointee = .haveData
                                return readBuf
                            } catch {
                                readErr = error
                                outStatus.pointee = .noDataNow
                                return nil
                            }
                        }
                        if let readErr {
                            throw UploadError.transcodeFailed(readErr.localizedDescription)
                        }
                        if status == .error {
                            throw UploadError.transcodeFailed(convertErr?.localizedDescription ?? "AVAudioConverter returned .error")
                        }
                        if outBuf.frameLength > 0 {
                            try outputFile.write(from: outBuf)
                        }
                        if status == .endOfStream { break }
                        if status == .inputRanDry && reachedEOF { break }
                    }
                } else {
                    while inputFile.framePosition < maxInputFrames {
                        readBuf.frameLength = 0
                        let toRead = AVAudioFrameCount(min(AVAudioFramePosition(readCapacity), maxInputFrames - inputFile.framePosition))
                        try inputFile.read(into: readBuf, frameCount: toRead)
                        if readBuf.frameLength == 0 { break }
                        try outputFile.write(from: readBuf)
                    }
                }
            }

            let data = try Data(contentsOf: tmpURL)
            guard !data.isEmpty else {
                throw UploadError.transcodeFailed("AAC 编码输出为空")
            }
            if FileManager.default.fileExists(atPath: cacheURL.path) {
                try? FileManager.default.removeItem(at: cacheURL)
            }
            try FileManager.default.moveItem(at: tmpURL, to: cacheURL)
            return data
        }.value
    }

    /// Requeues failed transcription chunks for `sessionID` on Mac (only the failed chunks, leaving
    /// healthy chunks untouched) and resets local failure backoff so progress updates immediately.
    func retryFailedTranscription(sessionID: UUID) async throws {
        guard let probe = speechStatusProvider() else {
            throw URLError(.cannotConnectToHost)
        }
        let sourceID = (try? await archive.remoteSourceID(forSession: sessionID))
            ?? "\(archive.libraryInstanceID.uuidString.lowercased())/\(sessionID.uuidString.lowercased())"
        try await probe.client.requestRetranscribe(sourceID: sourceID, onlyFailed: true, timeout: 20)
        _ = try? await archive.resetFailedMacAudioChunksForRetry(sessionID: sessionID)
        await refreshCounts()
        await onTranscriptsUpdated()
        if pendingCount > 0 || failedCount > 0 {
            requestUpload()
        }
        Task { [weak self] in
            await self?.syncRemoteTranscriptsFromMac(prioritySourceID: sourceID, maxWait: .seconds(10))
        }
    }

    /// Pulls Mac-authoritative MOSS + ReDimNet2+ transcripts and chunk statuses into local iPhone SQLite cache.
    /// Strictly serialized across callers so concurrent syncs never race on `cacheMacRemoteTranscript` version numbers.
    func syncRemoteTranscriptsFromMac(
        force: Bool = false,
        prioritySourceID: String? = nil,
        maxWait: Duration? = nil,
        cancelOnTimeout: Bool = false,
        quickBackground: Bool = false
    ) async {
        if let draining = drainingSyncTask {
            // Wait briefly for a cancelled previous sync to finish unwinding before touching SQLite.
            await Self.awaitTaskWithBudget(draining, maxWait: .seconds(2), cancelOnTimeout: false)
            if drainingSyncTask == draining { drainingSyncTask = nil }
            if Task.isCancelled { return }
        }
        if let existing = syncTask {
            await Self.awaitTaskWithBudget(existing, maxWait: maxWait, cancelOnTimeout: false)
            if (!force && prioritySourceID == nil) || Task.isCancelled { return }
            if let stillRunning = syncTask {
                await Self.awaitTaskWithBudget(stillRunning, maxWait: maxWait, cancelOnTimeout: false)
                if syncTask != nil || Task.isCancelled { return }
            }
        }
        let syncToken = UUID()
        syncTaskToken = syncToken
        let task = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                if self.syncTaskToken == syncToken {
                    self.syncTask = nil
                }
            }
            await self.runSerializedTranscriptSync(
                force: force,
                prioritySourceID: prioritySourceID,
                quickBackground: quickBackground
            )
        }
        syncTask = task
        await Self.awaitTaskWithBudget(task, maxWait: maxWait, cancelOnTimeout: cancelOnTimeout)
    }

    private static func awaitTaskWithBudget(
        _ task: Task<Void, Never>,
        maxWait: Duration?,
        cancelOnTimeout: Bool
    ) async {
        guard let maxWait else {
            await task.value
            return
        }
        final class ResumeGate: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Never>?
            private var finished = false
            private var timer: Task<Void, Never>?

            func attach(_ cont: CheckedContinuation<Void, Never>, timer: Task<Void, Never>) {
                let resumeImmediately: Bool = lock.withLock {
                    self.timer = timer
                    if finished { return true }
                    self.continuation = cont
                    return false
                }
                if resumeImmediately {
                    timer.cancel()
                    cont.resume()
                }
            }

            func finish() {
                let (cont, timer): (CheckedContinuation<Void, Never>?, Task<Void, Never>?) = lock.withLock {
                    guard !finished else { return (nil, nil) }
                    finished = true
                    let c = continuation
                    let t = self.timer
                    continuation = nil
                    self.timer = nil
                    return (c, t)
                }
                timer?.cancel()
                cont?.resume()
            }
        }
        let gate = ResumeGate()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let timer = Task {
                    try? await Task.sleep(for: maxWait)
                    guard !Task.isCancelled else { return }
                    if cancelOnTimeout { task.cancel() }
                    gate.finish()
                }
                gate.attach(continuation, timer: timer)
                Task {
                    await task.value
                    gate.finish()
                }
            }
        } onCancel: {
            if cancelOnTimeout { task.cancel() }
            gate.finish()
        }
    }

    private enum DeltaSyncOutcome {
        case handled(Bool)
        case fallback(latchImmediately: Bool)
    }

    private func deltaFallbackMode(for error: Error) -> Bool? {
        if case AgentClientError.http(let status, _, _, _) = error,
           status == 404 || status == 405 || status == 501 {
            return true
        }
        // Legacy Python Relay (`RelayError.unavailable` / `.protocolFailure`) and legacy WebRTC
        // (`AgentRTCError.disconnected`) reject unknown allowlist routes via `TransientTransportError`.
        // Probe fallback tentatively on unproven peers; only latch once legacy `/v1/source` succeeds.
        if deltaEndpointSupported == nil,
           let transient = error as? any TransientTransportError,
           transient.isTransientTransportFailure {
            return false
        }
        return nil
    }

    private nonisolated static func mapSourceTextSpansOffMainActor(
        _ spans: [SourceTextSpan]
    ) async -> [MacRemoteTranscriptSpanInput] {
        guard !spans.isEmpty else { return [] }
        return await Task.detached(priority: .utility) {
            spans.compactMap { sp in
                guard let uid = UUID(uuidString: sp.id),
                      let rawTxt = sp.text, !rawTxt.isEmpty,
                      let rec = sp.recordedAt else { return nil }
                let cleanTxt = TranscriptText.stripLeadingSpeakerBracket(rawTxt, speaker: sp.speaker)
                return MacRemoteTranscriptSpanInput(
                    id: uid,
                    text: cleanTxt,
                    recordedAt: Date(timeIntervalSince1970: rec),
                    endAt: sp.endAt.map { Date(timeIntervalSince1970: $0) },
                    speaker: sp.speaker,
                    isOwner: sp.isOwner,
                    timezoneOffset: sp.timezoneOffset
                )
            }
        }.value
    }

    /// Incrementally pulls only spans added/modified/deleted since the persisted `(generation, sync_seq)` cursor.
    /// Returns `.fallback` when the connected Mac does not support `/v1/source/delta`.
    private func downloadAndCacheMacSourceDelta(
        _ initialSource: ContextSource,
        sessionUUID: UUID,
        client: AgentClient,
        timeout: TimeInterval,
        notifyImmediately: Bool,
        quickBackground: Bool
    ) async throws -> DeltaSyncOutcome {
        let savedCursor = try await archive.macSyncedSourceCursor(sourceID: initialSource.id)
        var afterSeq = savedCursor?.syncSeq ?? 0
        var expectedGeneration = savedCursor?.generation
        let pageLimit = (!client.supportsLargePayloads || quickBackground || slowLinkBreatherRequired) ? 200 : 500
        var didApplyAny = false
        var pageGuard = 0

        while pageGuard < 256 {
            if Task.isCancelled { break }
            pageGuard += 1
            let page: SourceDeltaPage
            do {
                page = try await client.sourceDelta(
                    sourceID: initialSource.id,
                    afterSeq: afterSeq,
                    generation: expectedGeneration,
                    limit: pageLimit,
                    timeout: timeout
                )
                deltaEndpointSupported = true
            } catch {
                if !didApplyAny, let latchImmediately = deltaFallbackMode(for: error) {
                    if latchImmediately {
                        deltaEndpointSupported = false
                    }
                    return .fallback(latchImmediately: latchImmediately)
                }
                if didApplyAny && notifyImmediately {
                    await onTranscriptsUpdated()
                }
                throw error
            }

            let inputs = await Self.mapSourceTextSpansOffMainActor(page.spans)
            let deletedIDs = Set(page.deletedSpanIds.compactMap(UUID.init(uuidString:)))
            let applied = try await archive.applyMacRemoteTranscriptDelta(
                sessionID: sessionUUID,
                upsertedSpans: inputs,
                deletedSpanIDs: deletedIDs,
                resetExisting: page.resetRequired,
                macGeneration: page.generation,
                macVersion: page.version,
                deltaSource: (
                    sourceID: initialSource.id,
                    afterSeq: afterSeq,
                    nextSeq: page.nextSeq,
                    hasMore: page.hasMore,
                    completedRevision: page.hasMore ? nil : page.sourceRevision
                )
            )
            guard applied else { return .handled(false) }
            if !inputs.isEmpty || !deletedIDs.isEmpty || page.resetRequired {
                didApplyAny = true
            }
            if page.hasMore {
                knownSourceRevisions.removeValue(forKey: initialSource.id)
            } else {
                knownSourceRevisions[initialSource.id] = page.sourceRevision
                if let remoteEventsHash = initialSource.eventsHash,
                   !remoteEventsHash.isEmpty,
                   knownEventHashes[initialSource.id] != remoteEventsHash {
                    if await refreshMacEventWindowsOnly(
                        initialSource,
                        sessionUUID: sessionUUID,
                        client: client,
                        timeout: timeout
                    ) {
                        didApplyAny = true
                    }
                }
                if notifyImmediately && didApplyAny {
                    await onTranscriptsUpdated()
                }
                return .handled(true)
            }
            guard page.nextSeq > afterSeq || page.resetRequired else { break }
            afterSeq = page.nextSeq
            expectedGeneration = page.generation
        }

        if notifyImmediately && didApplyAny {
            await onTranscriptsUpdated()
        }
        return .handled(false)
    }

    private func downloadAndCacheMacSource(
        _ initialSource: ContextSource,
        sessionUUID: UUID,
        client: AgentClient,
        timeout: TimeInterval,
        restoreIfMissing: Bool = false,
        notifyImmediately: Bool = true,
        quickBackground: Bool = false
    ) async throws -> Bool {
        var tentativeDeltaFallback = false
        if !restoreIfMissing && deltaEndpointSupported != false {
            switch try await downloadAndCacheMacSourceDelta(
                initialSource,
                sessionUUID: sessionUUID,
                client: client,
                timeout: timeout,
                notifyImmediately: notifyImmediately,
                quickBackground: quickBackground
            ) {
            case .handled(let complete):
                return complete
            case .fallback(let latchImmediately):
                tentativeDeltaFallback = !latchImmediately
            }
        }
        var currentSource = initialSource
        var retriedConflict = false
        while true {
            do {
                let (macGen, macVer) = Self.parseRevision(currentSource.revision)
                var allRawSpans: [SourceTextSpan] = []
                var seenSpanIDs = Set<String>()
                var latestEventWindows: [ContextEventWindow]? = nil
                var latestEventsHash: String? = nil
                var latestEarlyHour: Int? = nil
                var textOffset = 0
                var resumedFromSavedPages = false
                if !restoreIfMissing {
                    let saved = try await archive.macTranscriptDownloadPages(sourceID: currentSource.id, revision: currentSource.revision)
                    if !saved.isEmpty {
                        let restored = try await Task.detached(priority: .utility) { () throws -> ([SourceTextSpan], Set<String>, Int) in
                            var decodedSpans: [SourceTextSpan] = []
                            var seen = Set<String>()
                            var nextOffset = 0
                            let decoder = JSONDecoder()
                            for page in saved {
                                let spans = try decoder.decode([SourceTextSpan].self, from: page.spans)
                                for sp in spans where seen.insert(sp.id).inserted {
                                    decodedSpans.append(sp)
                                }
                                nextOffset = page.nextOffset
                            }
                            return (decodedSpans, seen, nextOffset)
                        }.value
                        allRawSpans = restored.0
                        seenSpanIDs = restored.1
                        textOffset = restored.2
                        resumedFromSavedPages = textOffset > 0
                    }
                }
                var pageGuard = 0
                var completedAllPages = false
                while pageGuard < 512 {
                    if Task.isCancelled { break }
                    pageGuard += 1
                    // Pick page size by transport cap + link speed/budget:
                    // - Relay (!supportsLargePayloads): 16,000 chars (~35-42 KB gzipped)
                    // - Slow DERP or short quickBackground (10s timeout): 24,000 chars (~45-65 KB gzipped)
                    //   so pages checkpoint promptly while Mac's 180s snapshot pinning prevents 409 livelocks
                    // - Fast Tailscale/direct foreground: 96,000 chars (1 round-trip; older Macs clamp to 24,000).
                    let pageLimit: Int
                    if !client.supportsLargePayloads {
                        pageLimit = 16_000
                    } else if quickBackground || slowLinkBreatherRequired {
                        pageLimit = 24_000
                    } else {
                        pageLimit = 96_000
                    }
                    let textPage = try await client.sourceText(
                        currentSource,
                        offset: textOffset,
                        limit: pageLimit,
                        compact: true,
                        timeout: timeout
                    )
                    if tentativeDeltaFallback {
                        deltaEndpointSupported = false
                        tentativeDeltaFallback = false
                    }
                    guard textPage.sourceRevision == currentSource.revision, textPage.offset == textOffset,
                          textPage.end >= textOffset, textPage.end <= textPage.totalCharacters,
                          textPage.nextOffset == (textPage.end < textPage.totalCharacters ? textPage.end : nil),
                          textPage.nextOffset == nil || textPage.end > textOffset else {
                        throw ArchiveError.invalidQuery
                    }
                    if let batchSpans = textPage.spans {
                        for sp in batchSpans where seenSpanIDs.insert(sp.id).inserted {
                            allRawSpans.append(sp)
                        }
                    }
                    if textOffset == 0, let evWindows = textPage.eventWindows {
                        latestEventWindows = evWindows
                        latestEventsHash = textPage.eventsHash ?? currentSource.eventsHash
                        latestEarlyHour = textPage.earlyHour
                    }
                    if let next = textPage.nextOffset, next > textOffset {
                        if !restoreIfMissing {
                            let pageSpans = textPage.spans ?? []
                            let encodedSpans = try await Task.detached(priority: .utility) {
                                try JSONEncoder().encode(pageSpans)
                            }.value
                            try await archive.saveMacTranscriptDownloadPage(
                                sourceID: currentSource.id, revision: currentSource.revision, sessionID: sessionUUID,
                                offset: textOffset, nextOffset: next,
                                spans: encodedSpans
                            )
                        }
                        textOffset = next
                    } else {
                        completedAllPages = true
                        break
                    }
                }

                guard completedAllPages else { return false }

                guard !allRawSpans.isEmpty else {
                    knownSourceRevisions[currentSource.id] = currentSource.revision
                    try? await archive.setMacSyncedSourceRevision(sourceID: currentSource.id, revision: currentSource.revision)
                    if let evWindows = latestEventWindows {
                        _ = await persistMacEventWindows(
                            sourceID: currentSource.id,
                            sessionUUID: sessionUUID,
                            windows: evWindows,
                            earlyHour: latestEarlyHour ?? TranscriptReadingBoundary.resolvedHour(),
                            eventsHash: latestEventsHash ?? currentSource.eventsHash
                        )
                    }
                    return true
                }

                let inputs = await Self.mapSourceTextSpansOffMainActor(allRawSpans)
                if !inputs.isEmpty {
                    if restoreIfMissing {
                        let remoteChunks = try await fetchRemoteAudioChunksForRestore(
                            sourceID: currentSource.id,
                            client: client,
                            timeout: timeout
                        )
                        try Task.checkCancellation()
                        try await archive.restoreMacRemoteSession(
                            sessionID: sessionUUID,
                            remoteSourceID: currentSource.id,
                            spans: inputs,
                            remoteAudioChunks: remoteChunks,
                            macGeneration: macGen,
                            macVersion: macVer,
                            audioLookupConfirmed: true
                        )
                    } else {
                        try await archive.cacheMacRemoteTranscript(
                            sessionID: sessionUUID,
                            spans: inputs,
                            macGeneration: macGen,
                            macVersion: macVer
                        )
                    }
                    knownSourceRevisions[currentSource.id] = currentSource.revision
                    try? await archive.setMacSyncedSourceRevision(sourceID: currentSource.id, revision: currentSource.revision)
                    if let evWindows = latestEventWindows {
                        _ = await persistMacEventWindows(
                            sourceID: currentSource.id,
                            sessionUUID: sessionUUID,
                            windows: evWindows,
                            earlyHour: latestEarlyHour ?? TranscriptReadingBoundary.resolvedHour(),
                            eventsHash: latestEventsHash ?? currentSource.eventsHash
                        )
                    } else if resumedFromSavedPages,
                              let remoteEventsHash = currentSource.eventsHash,
                              !remoteEventsHash.isEmpty,
                              knownEventHashes[currentSource.id] != remoteEventsHash {
                        _ = await refreshMacEventWindowsOnly(
                            currentSource,
                            sessionUUID: sessionUUID,
                            client: client,
                            timeout: timeout
                        )
                    }
                    if notifyImmediately {
                        await onTranscriptsUpdated()
                    }
                    return true
                }
                knownSourceRevisions[currentSource.id] = currentSource.revision
                try? await archive.setMacSyncedSourceRevision(sourceID: currentSource.id, revision: currentSource.revision)
                return false
            } catch let error as AgentClientError {
                guard case .http(409, _, _, _) = error else {
                    throw error
                }
                recentConflict409Count += 1
                guard !retriedConflict && !Task.isCancelled else {
                    throw error
                }
                // Active recording advanced revision mid-pagination; refresh metadata once and retry cleanly.
                retriedConflict = true
                let refreshedPage = try await client.sources(
                    after: nil,
                    summarize: false,
                    limit: 25,
                    metadataOnly: true,
                    order: "updated_desc",
                    timeout: timeout
                )
                guard let latest = refreshedPage.items.first(where: { $0.id == currentSource.id }),
                      latest.revision != currentSource.revision else {
                    return false
                }
                currentSource = latest
            }
        }
    }

    private func runSerializedTranscriptSync(force: Bool, prioritySourceID: String?, quickBackground: Bool) async {
        guard let probe = speechStatusProvider() else { return }
        let client = probe.client
        if !hydratedSourceRevisions {
            if let persisted = try? await archive.macSyncedSourceRevisions() {
                knownSourceRevisions = persisted
            }
            if let persistedHashes = try? await archive.macSyncedEventHashes() {
                knownEventHashes = persistedHashes
            }
            hydratedSourceRevisions = true
        }
        var pendingUIRefresh = false
        var clearedRevisionsForForce = false
        var syncedOrCurrentSessions = Set<UUID>()
        var failedTranscriptSessions = Set<UUID>()
        var localVersions = (try? await archive.localSessionVersions()) ?? [:]
        let deletedSessionIDs = (try? await archive.localDeletedSessionIDs()) ?? []
        var macOwnedSessions = (try? await archive.macAuthoritativeSessionIDs()) ?? []
        var remoteSourceIDsBySession = (try? await archive.macRestoredSourceIDsBySession()) ?? [:]
        let libPrefix = archive.libraryInstanceID.uuidString.lowercased() + "/"
        let targetSourceID = prioritySourceID?.lowercased()
        let sourcesTimeout: TimeInterval = quickBackground ? 8 : 20
        let sourceTextTimeout: TimeInterval = quickBackground ? 10 : 25
        let maxSourcesPages = targetSourceID != nil ? 4 : (quickBackground ? 1 : 32)
        let maxUpdatedSessions = targetSourceID != nil ? 1 : (quickBackground ? 2 : Int.max)

        do {
            // 1. Pull updated transcripts FIRST via lightweight metadata_only + updated_desc + compact pages
            // BEFORE settling `"done"` chunk statuses, so a session NEVER disappears from
            // the timeline if its transcript pull fails or times out partway through.
            var cursor: String? = nil
            var seenCursors = Set<String>()
            var fetchedPages = 0
            var syncedUpdatedSessions = 0
            var syncedEventsOnlyCount = 0
            let maxEventsOnlyPerSync = quickBackground ? 2 : 8
            let passiveEventBackfillCutoff = Date().timeIntervalSince1970 - 7 * 86_400
            var restoredSessionsCount = 0
            var foundTargetSource = false
            repeat {
                if Task.isCancelled { break }
                fetchedPages += 1
                let page = try await client.sources(
                    after: cursor,
                    summarize: false,
                    limit: (quickBackground || targetSourceID != nil) ? 25 : 100,
                    metadataOnly: true,
                    order: "updated_desc",
                    timeout: sourcesTimeout
                )
                if force && targetSourceID == nil && !clearedRevisionsForForce {
                    clearedRevisionsForForce = true
                    knownSourceRevisions.removeAll()
                    knownEventHashes.removeAll()
                    try? await archive.clearMacSyncedSourceRevisions()
                }
                var sawNewOrChangedInPage = false
                for src in page.items {
                    if Task.isCancelled { break }
                    let sourceParts = src.id.split(separator: "/", maxSplits: 1)
                    guard sourceParts.count == 2,
                          UUID(uuidString: String(sourceParts[0])) != nil,
                          let sessionUUID = UUID(uuidString: String(sourceParts[1])) else { continue }
                    let isLocalLibrarySource = src.id.lowercased().hasPrefix(libPrefix)
                    if let targetSourceID {
                        guard src.id.lowercased() == targetSourceID else { continue }
                        foundTargetSource = true
                    }
                    if deletedSessionIDs.contains(sessionUUID) || src.revision.hasSuffix(":1") {
                        knownSourceRevisions[src.id] = src.revision
                        continue
                    }
                    if !force && targetSourceID == nil && knownSourceRevisions[src.id] == src.revision {
                        syncedOrCurrentSessions.insert(sessionUUID)
                        if let remoteEventsHash = src.eventsHash,
                           !remoteEventsHash.isEmpty,
                           knownEventHashes[src.id] != remoteEventsHash,
                           syncedEventsOnlyCount < maxEventsOnlyPerSync,
                           localVersions[sessionUUID] != nil,
                           (isLocalLibrarySource || remoteSourceIDsBySession[sessionUUID]?.lowercased() == src.id.lowercased()) {
                            let isPassiveUpgradeBackfill = knownEventHashes[src.id] == nil
                            let isRecentForBackfill = (src.recordedAt ?? passiveEventBackfillCutoff) >= passiveEventBackfillCutoff
                            if !isPassiveUpgradeBackfill || isRecentForBackfill {
                                if await refreshMacEventWindowsOnly(
                                    src,
                                    sessionUUID: sessionUUID,
                                    client: client,
                                    timeout: sourceTextTimeout
                                ) {
                                    syncedEventsOnlyCount += 1
                                    pendingUIRefresh = true
                                    if !isPassiveUpgradeBackfill {
                                        sawNewOrChangedInPage = true
                                    }
                                }
                            }
                        }
                        continue
                    }
                    if let targetSourceID, src.id.lowercased() == targetSourceID, knownSourceRevisions[src.id] == src.revision {
                        syncedOrCurrentSessions.insert(sessionUUID)
                        if let remoteEventsHash = src.eventsHash,
                           !remoteEventsHash.isEmpty,
                           knownEventHashes[src.id] != remoteEventsHash {
                            if await refreshMacEventWindowsOnly(
                                src,
                                sessionUUID: sessionUUID,
                                client: client,
                                timeout: sourceTextTimeout
                            ) {
                                pendingUIRefresh = true
                            }
                        }
                        break
                    }

                    let restoreIfMissing: Bool
                    if let local = localVersions[sessionUUID] {
                        // Existing local session: only accept updates from this device's library or the
                        // exact remote_source_id that originally restored/owns this session on Mac.
                        let owningRemoteID = remoteSourceIDsBySession[sessionUUID]?.lowercased()
                        guard isLocalLibrarySource || owningRemoteID == src.id.lowercased() else {
                            if owningRemoteID != nil {
                                knownSourceRevisions[src.id] = src.revision
                            }
                            continue
                        }
                        let (macGen, macVer) = Self.parseRevision(src.revision)
                        if !force,
                           targetSourceID == nil,
                           !macOwnedSessions.contains(sessionUUID),
                           local.transcriptVersion > 0,
                           let mg = macGen, let mv = macVer,
                           (local.generation > mg || (local.generation == mg && local.transcriptVersion >= mv)) {
                            // Pre-migration historical recording is already up-to-date locally; record revision
                            // without transferring megabytes of old transcripts over mobile/DERP links.
                            knownSourceRevisions[src.id] = src.revision
                            syncedOrCurrentSessions.insert(sessionUUID)
                            try? await archive.setMacSyncedSourceRevision(sourceID: src.id, revision: src.revision)
                            continue
                        }
                        restoreIfMissing = false
                    } else {
                        // Historical Mac recording not yet present on this iPhone (e.g. TestFlight switch
                        // or new phone): restore read-only transcript + Mac playback metadata automatically.
                        restoreIfMissing = true
                    }

                    if syncedUpdatedSessions >= maxUpdatedSessions { break }
                    sawNewOrChangedInPage = true
                    let shouldNotifyNow: Bool
                    if restoreIfMissing {
                        // Surface the 3 newest restored sessions immediately, then coalesce UI refreshes every 8.
                        let nextRestored = restoredSessionsCount + 1
                        shouldNotifyNow = nextRestored <= 3 || (nextRestored % 8 == 0)
                    } else {
                        shouldNotifyNow = true
                    }
                    do {
                        let cached = try await downloadAndCacheMacSource(
                            src,
                            sessionUUID: sessionUUID,
                            client: client,
                            timeout: sourceTextTimeout,
                            restoreIfMissing: restoreIfMissing,
                            notifyImmediately: shouldNotifyNow,
                            quickBackground: quickBackground
                        )
                        if cached {
                            syncedOrCurrentSessions.insert(sessionUUID)
                            syncedUpdatedSessions += 1
                            if restoreIfMissing {
                                restoredSessionsCount += 1
                                let (mg, mv) = Self.parseRevision(src.revision)
                                localVersions[sessionUUID] = (generation: mg ?? 1, transcriptVersion: mv ?? 1)
                                macOwnedSessions.insert(sessionUUID)
                                remoteSourceIDsBySession[sessionUUID] = src.id.lowercased()
                            }
                            if shouldNotifyNow {
                                pendingUIRefresh = false
                            } else {
                                pendingUIRefresh = true
                            }
                        } else {
                            failedTranscriptSessions.insert(sessionUUID)
                        }
                    } catch {
                        if Task.isCancelled || AgentTransportFailure.isCancelled(error) { break }
                        if case AgentClientError.http(401, _, _, _) = error {
                            throw error
                        }
                        failedTranscriptSessions.insert(sessionUUID)
                        // Isolate per-source HTTP 409 (active recording updated mid-pagination) so remaining sources still sync.
                        logger.debug("Skipped source \(src.id, privacy: .public) during sync: \(error.localizedDescription, privacy: .public)")
                        continue
                    }
                    if foundTargetSource { break }
                }
                if Task.isCancelled || foundTargetSource || fetchedPages >= maxSourcesPages || syncedUpdatedSessions >= maxUpdatedSessions {
                    cursor = nil
                } else if let next = page.nextCursor, seenCursors.insert(next).inserted {
                    if !force, targetSourceID == nil, !sawNewOrChangedInPage, next.contains("|") {
                        // Server confirmed `updated_desc` ordering and this entire page was already
                        // up-to-date locally; older pages do not need to be fetched.
                        cursor = nil
                    } else {
                        cursor = next
                    }
                } else {
                    cursor = nil
                }
            } while cursor != nil

            // Targeted single-source sync (e.g. speaker bind/reject) skips chunk polling and status probe for sub-second UX.
            if targetSourceID != nil {
                if pendingUIRefresh {
                    await onTranscriptsUpdated()
                }
                return
            }

            // 2. Self-heal any previously restored placeholder sessions whose initial audio-chunk lookup
            // was interrupted before this fix; confirmed audio-less sessions are marked once and skipped thereafter.
            if !quickBackground && !Task.isCancelled,
               let placeholders = try? await archive.macRestoredPlaceholderSessions(limit: 8),
               !placeholders.isEmpty {
                for placeholder in placeholders {
                    if Task.isCancelled { break }
                    do {
                        let remoteChunks = try await fetchRemoteAudioChunksForRestore(
                            sourceID: placeholder.remoteSourceID,
                            client: client,
                            timeout: sourceTextTimeout
                        )
                        try Task.checkCancellation()
                        if remoteChunks.isEmpty {
                            try? await archive.markMacRestoredAudioUnavailable(sessionID: placeholder.sessionID)
                        } else if try await archive.upgradeRestoredSessionAudioChunks(
                            sessionID: placeholder.sessionID,
                            remoteSourceID: placeholder.remoteSourceID,
                            remoteAudioChunks: remoteChunks
                        ) {
                            pendingUIRefresh = true
                        }
                    } catch {
                        if Task.isCancelled || AgentTransportFailure.isCancelled(error) { break }
                        if case AgentClientError.http(401, _, _, _) = error {
                            throw error
                        }
                        logger.debug("Deferred placeholder audio backfill for \(placeholder.remoteSourceID, privacy: .public): \(error.localizedDescription, privacy: .public)")
                        break
                    }
                }
            }

            // 3. Settle uploaded chunks (`done` / `silent` / `failed`, plus re-queue if Mac reports `uploaded: false`).
            // Only settle `"done"` for sessions whose transcripts are confirmed synced (or already present locally)
            // so pending recordings never vanish from the timeline before their transcript spans arrive.
            if !Task.isCancelled {
                var unsettledOffset = 0
                var seenUnsettledIDs = Set<UUID>()
                var requeuedAny = false
                let maxBatchPages = quickBackground ? 1 : 16
                for _ in 0..<maxBatchPages {
                    if Task.isCancelled { break }
                    guard let unsettled = try? await archive.uploadedUnsettledMacAudioChunks(limit: 64, offset: unsettledOffset),
                          !unsettled.isEmpty else { break }
                    let freshBatch = unsettled.filter { seenUnsettledIDs.insert($0.chunkID).inserted }
                    if freshBatch.isEmpty { break }
                    let batch = try await client.audioChunkBatchStatus(chunkIDs: freshBatch.map { $0.chunkID.uuidString.lowercased() })
                    var statusUpdates: [UUID: String] = [:]
                    var missingOnMac: [UUID] = []
                    for item in freshBatch {
                        let key = item.chunkID.uuidString.lowercased()
                        guard let entry = batch.statuses[key] else { continue }
                        if !entry.uploaded {
                            missingOnMac.append(item.chunkID)
                        } else if let txState = entry.transcriptionStatus {
                            if txState == "silent" || txState == "failed" || (item.wasFailed && ["pending", "processing"].contains(txState)) {
                                statusUpdates[item.chunkID] = txState
                            } else if txState == "done" {
                                let transcriptReady = !failedTranscriptSessions.contains(item.sessionID)
                                    && (syncedOrCurrentSessions.contains(item.sessionID) || (localVersions[item.sessionID]?.transcriptVersion ?? 0) > 0)
                                if transcriptReady {
                                    statusUpdates[item.chunkID] = txState
                                }
                            }
                        }
                    }
                    var settledThisPage = 0
                    if !statusUpdates.isEmpty, let count = try? await archive.markMacAudioChunksStatus(statusUpdates) {
                        // Confirmed failures also leave this page until their next status poll.
                        settledThisPage += statusUpdates.values.filter { ["done", "silent", "failed"].contains($0) }.count
                        if count > 0 { pendingUIRefresh = true }
                    }
                    if !missingOnMac.isEmpty {
                        let count = (try? await archive.requeueMissingRemoteMacAudioChunks(missingOnMac)) ?? 0
                        settledThisPage += count
                        if count > 0 {
                            requeuedAny = true
                            pendingUIRefresh = true
                        }
                    }
                    if unsettled.count < 64 { break }
                    // Advance past chunks still genuinely pending/processing on Mac.
                    unsettledOffset += max(0, unsettled.count - settledThisPage)
                }
                if requeuedAny && !quickBackground {
                    await refreshCounts()
                    requestUpload()
                }
            }

            // 3. Best-effort foreground Mac queue status probe (non-blocking for transcripts).
            if !quickBackground && !Task.isCancelled {
                do {
                    _ = try await probe.refresh()
                } catch {
                    if case AgentClientError.http(401, _, _, _) = error {
                        throw error
                    }
                    logger.debug("Transcription status probe skipped: \(error.localizedDescription, privacy: .public)")
                }
            }

            if !Task.isCancelled {
                lastSyncedTranscriptsAt = Date()
            }
        } catch {
            if case AgentClientError.http(401, _, _, _) = error {
                onAuthenticationRequired(error)
            }
            logger.debug("Remote transcript sync skipped: \(error.localizedDescription, privacy: .public)")
        }

        if pendingUIRefresh {
            await onTranscriptsUpdated()
        }
    }

    private func fetchRemoteAudioChunksForRestore(
        sourceID: String,
        client: AgentClient,
        timeout: TimeInterval
    ) async throws -> [MacRemoteAudioChunkInput] {
        do {
            let chunkResponse = try await client.sourceAudioChunks(sourceID: sourceID, timeout: timeout)
            return chunkResponse.chunks.compactMap { item in
                guard item.exists, let cid = UUID(uuidString: item.chunkId) else { return nil }
                return MacRemoteAudioChunkInput(
                    chunkID: cid,
                    sequence: item.chunkSeq,
                    recordedAt: Date(timeIntervalSince1970: item.recordedAt),
                    durationSeconds: item.durationSec,
                    codec: item.codec,
                    byteCount: Int64(max(1, item.byteSize)),
                    existsOnMac: item.exists
                )
            }
        } catch let error as AgentClientError {
            if case .http(let status, _, _, _) = error, status == 404 || status == 405 || status == 501 {
                // Legacy Mac servers without GET /context/v1/audio/chunks still restore searchable transcripts.
                return []
            }
            throw error
        }
    }

    @discardableResult
    private func persistMacEventWindows(
        sourceID: String,
        sessionUUID: UUID,
        windows: [ContextEventWindow],
        earlyHour: Int,
        eventsHash: String?
    ) async -> Bool {
        let mapped: [MacEventWindowInput] = windows.compactMap { win in
            guard let firstID = UUID(uuidString: win.firstSpanId),
                  let lastID = UUID(uuidString: win.lastSpanId) else { return nil }
            let chapters = (win.chapters ?? []).map {
                TimelineChapter(at: Date(timeIntervalSince1970: $0.at), title: $0.title)
            }
            return MacEventWindowInput(
                startAt: Date(timeIntervalSince1970: win.startAt),
                endAt: Date(timeIntervalSince1970: win.endAt),
                firstSpanID: firstID,
                lastSpanID: lastID,
                timezoneOffset: win.timezoneOffset,
                scene: win.scene,
                chapters: chapters
            )
        }
        do {
            let persisted = try await archive.replaceMacEventWindows(
                sessionID: sessionUUID,
                earlyHour: earlyHour,
                windows: mapped,
                eventsHashSourceID: sourceID,
                eventsHash: eventsHash
            )
            if persisted, let eventsHash, !eventsHash.isEmpty {
                knownEventHashes[sourceID] = eventsHash
            }
            return persisted
        } catch {
            logger.debug("Failed persisting Mac event windows for \(sourceID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func refreshMacEventWindowsOnly(
        _ source: ContextSource,
        sessionUUID: UUID,
        client: AgentClient,
        timeout: TimeInterval
    ) async -> Bool {
        do {
            let page = try await client.sourceText(
                source,
                offset: 0,
                limit: 1,
                compact: true,
                eventsOnly: true,
                timeout: timeout
            )
            guard let evWindows = page.eventWindows else { return false }
            return await persistMacEventWindows(
                sourceID: source.id,
                sessionUUID: sessionUUID,
                windows: evWindows,
                earlyHour: page.earlyHour ?? TranscriptReadingBoundary.resolvedHour(),
                eventsHash: page.eventsHash ?? source.eventsHash
            )
        } catch {
            logger.debug("Skipped events-only refresh for \(source.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private static func parseRevision(_ revision: String) -> (Int64?, Int64?) {
        let parts = revision.split(separator: ":")
        guard parts.count >= 2, let g = Int64(parts[0]), let v = Int64(parts[1]) else {
            return (nil, nil)
        }
        return (g, v)
    }
}

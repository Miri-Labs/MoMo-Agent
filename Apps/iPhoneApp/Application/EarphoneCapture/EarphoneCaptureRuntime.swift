import Foundation
import Observation
import UIKit
import MoMoArchive
import MoMoContracts
import MoMoRecording
import MoMoVoiceLink
import MoMoWakeWord

enum EarphoneCaptureStatus: Equatable {
    case off, starting, recording, otherAudioPlaying, headsetUnavailable, interrupted
    case failed(String)
}

/// Continuous capture through a Bluetooth earphone. Only earphone (HFP) audio is saved: while another
/// app plays audio, or the earphone is gone, the built-in microphone runs unsaved so the background
/// audio session survives and capture can resume without the app returning to the foreground.
@MainActor @Observable
final class EarphoneCaptureRuntime {
    private static let pollInterval: TimeInterval = 0.25
    private static let latePoll: TimeInterval = 0.5
    /// Pauses shorter than this, such as a track change, do not switch the earphone to HFP.
    private static let quietDelay: TimeInterval = 3
    /// A failed switch retries after 1 s, then backs off up to a minute, so a stuck route is not churned.
    private static let retryDelays: [TimeInterval] = [1, 3, 6, 12, 24, 48, 60]
    /// A switch can fail once while the earphone is still changing profile, for example when playback
    /// starts right after HFP comes up. Only repeated failures are shown as an error.
    private static let failuresBeforeError = 3
    /// While no audio runs at all, iOS suspends the app within about half a minute, so waiting longer
    /// between attempts would waste what is left of it.
    private static let longestSilentDelay: TimeInterval = 2
    private static let microphoneAttempts = 3
    private static let microphoneAttemptGap: Duration = .milliseconds(300)
    private static let microphoneRetryDelay: TimeInterval = 5
    /// A poll this late means iOS had suspended the app, which breaks its network connections.
    private static let suspendedPoll: TimeInterval = 5
    /// The voice desk greets the wearer itself; the chime only covers a desk that takes longer than this.
    private static let greetingPatience: Duration = .milliseconds(1_500)

    private enum Target: Equatable { case headset, standby(EarphoneCaptureStatus) }

    private struct Epoch {
        let sessionID: UUID
        let id: UUID
        let worker: Task<Int64, any Error>
    }

    let settings: CaptureDeviceSettings
    private(set) var status: EarphoneCaptureStatus = .off
    private(set) var headsetName: String?
    /// Saved earphone audio in the current recording session.
    private(set) var savedSeconds: TimeInterval = 0
    private(set) var deliveryFailure: String?
    var isActive: Bool { sessionID != nil }
    var isInVoiceCall: Bool { voiceCall != nil }
    @ObservationIgnored var onWillClaimAudioSession: (@MainActor () async -> Void)?
    @ObservationIgnored var onDelivered: (@MainActor ([UUID]) async -> Void)?
    @ObservationIgnored var onYieldShutdownForTesting: (@MainActor () async -> Void)?
    /// 16 kHz frames of earphone microphone audio while it is being saved; silent in standby.
    @ObservationIgnored let liveAudio = LiveAudioHub()
    /// Debug builds and test installs: `-MoMoDebugLiveAudioWAV YES` writes the live stream to WAV files.
    static let liveAudioWAVDefaultsKey = "MoMoDebugLiveAudioWAV"
    @ObservationIgnored private var liveAudioRecorder: LiveAudioWAVRecorder?
    /// Runs only when a model package was copied into the data container; no build carries one.
    @ObservationIgnored private var wakeWord: WakeWordListener?
    @ObservationIgnored private var wakeChime: WakeWordChime?
    /// Checks whose voice the wake was; nil unless a voiceprint was copied into the data container.
    @ObservationIgnored private var voiceprint: WakeVoiceprintGate?
    /// A wake opens a conversation with the voice desk on a Mac, but only when `VoiceLink.json` was
    /// copied into the data container.
    @ObservationIgnored var dialVoiceDesk: VoiceLinkCall.Dial?
    @ObservationIgnored var onVoiceCallEnded: (@MainActor () -> Void)?
    /// Runs after each check of the way to the voice desk, except during a conversation.
    @ObservationIgnored var onVoiceDeskChecked: (@MainActor () -> Void)?
    @ObservationIgnored private var deskReadiness: VoiceLinkReadiness?
    @ObservationIgnored private var voiceLink: VoiceLinkConfiguration?
    @ObservationIgnored private var voiceCall: Task<Void, Never>?
    @ObservationIgnored private var closingChime: WakeWordChime?

    @ObservationIgnored private let store: RecordingStore
    @ObservationIgnored private let delivery: EarphoneLocalDelivery
    @ObservationIgnored private let route = EarphoneAudioRoute()
    @ObservationIgnored private let deviceID: UUID
    @ObservationIgnored private let sourceBuild: String
    @ObservationIgnored private let encoderDirectory: URL
    @ObservationIgnored private var prepared = false
    @ObservationIgnored private var sessionID: UUID?
    @ObservationIgnored private var target: Target?
    @ObservationIgnored private var engine: AudioCaptureEngine?
    @ObservationIgnored private var keepAliveDrain: Task<Void, Never>?
    @ObservationIgnored private var silence: SilentPlayback?
    /// Held while no audio runs, from the start of a switch until one succeeds: iOS would suspend the app
    /// before it can retry.
    @ObservationIgnored private var recoveryTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var epoch: Epoch?
    @ObservationIgnored private var epochFrames: Int64 = 0
    @ObservationIgnored private var sealedSeconds: TimeInterval = 0
    @ObservationIgnored private var poll: Timer?
    @ObservationIgnored private var retryAfter: TimeInterval = 0
    @ObservationIgnored private var consecutiveFailures = 0
    /// Neither a microphone nor silence has run since an interruption or a failed switch.
    @ObservationIgnored private var audioLost = false
    @ObservationIgnored private var microphoneRetryAfter: TimeInterval = 0
    @ObservationIgnored private let log: EarphoneCaptureLog
    @ObservationIgnored private var lastOtherAudio: TimeInterval = -.infinity
    @ObservationIgnored private var otherAudioSeen = false
    @ObservationIgnored private var lastPoll: TimeInterval?
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var pendingOperations = 0
    @ObservationIgnored private var audioSessionLeases: Set<UUID> = []
    @ObservationIgnored private var activeYieldOperation: Task<Void, Never>?
    private static let legacyYieldLeaseID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    var isAudioSessionYielded: Bool { !audioSessionLeases.isEmpty }
    var activeAudioSessionLeaseCount: Int { audioSessionLeases.count }
    private var yielded: Bool { !audioSessionLeases.isEmpty }
    @ObservationIgnored private var delivering = false
    @ObservationIgnored private var deliveryRequested = false

    init(store: RecordingStore, archive: ArchiveStore, deviceID: UUID, sourceBuild: String,
         directory: URL, settings: CaptureDeviceSettings) {
        self.store = store
        self.deviceID = deviceID
        self.sourceBuild = sourceBuild
        self.settings = settings
        encoderDirectory = directory.appendingPathComponent("Encoding", isDirectory: true)
        log = EarphoneCaptureLog(directory: directory)
        delivery = EarphoneLocalDelivery(store: store, archive: archive, deviceID: deviceID,
                                         stagingURL: directory.appendingPathComponent("Staging", isDirectory: true))
        route.onEvent = { [weak self] event in self?.handle(event) }
        route.onHint = { [weak self] in self?.evaluate(trigger: "hint") }
        // Every directory below holds microphone audio, and excluding this one covers what is inside,
        // including files older builds wrote. Debug audio is only written once that succeeded.
        do {
            guard try ArchiveFilePolicy.prepareDirectory(directory) else { throw CocoaError(.fileWriteNoPermission) }
        } catch {
            log.record("filePolicy.failed", ["error": EarphoneCaptureLog.describe(error)])
            return
        }
        if UserDefaults.standard.bool(forKey: Self.liveAudioWAVDefaultsKey) {
            liveAudioRecorder = LiveAudioWAVRecorder(hub: liveAudio,
                                                     directory: directory.appendingPathComponent("LiveAudioDebug", isDirectory: true))
        }
        startWakeWord(in: directory)
    }

    private func startWakeWord(in directory: URL) {
        let model = directory.appendingPathComponent("WakeWordModel", isDirectory: true)
        guard FileManager.default.fileExists(atPath: model.appendingPathComponent("spec.json").path) else { return }
        do { wakeChime = try WakeWordChime() }
        catch { log.record("wakeword.chime", ["error": EarphoneCaptureLog.describe(error)]) }
        do { voiceLink = try VoiceLinkConfiguration.load(from: directory.appendingPathComponent("VoiceLink.json")) }
        catch { log.record("voicelink.configuration", ["error": EarphoneCaptureLog.describe(error)]) }
        loadVoiceprint(from: directory.appendingPathComponent("WakeVoiceprint", isDirectory: true))
        wakeWord = WakeWordListener(hub: liveAudio, model: model,
                                    clips: directory.appendingPathComponent("WakeWordClips", isDirectory: true)) { [weak self, log] event in
            Task { @MainActor in
                switch event {
                case .ready: log.record("wakeword.ready")
                case .candidate(let score, let clip, let wakeAudio):
                    log.record(score.wake ? "wakeword.wake" : "wakeword.candidate",
                               ["stage1": "\(score.stage1)", "stage2": score.stage2.map { "\($0)" } ?? "", "clip": clip ?? ""])
                    if let wakeAudio { await self?.wokeUp(by: wakeAudio) }
                case .failed(let error): log.record("wakeword.failed", ["error": "\(error)"])
                }
            }
        }
    }

    private func loadVoiceprint(from directory: URL) {
        do {
            guard let enrolled = try WakeVoiceprint.load(from: directory) else { return }
            let gate = WakeVoiceprintGate(enrolled, directory: directory)
            voiceprint = gate
            Task { [log] in
                do {
                    let seconds = try await gate.rehearse()
                    log.record("voiceprint.ready", ["mode": gate.mode.rawValue, "ms": "\(Int(seconds * 1_000))"])
                } catch { log.record("voiceprint.failed", ["error": "\(error)"]) }
            }
        } catch { log.record("voiceprint.failed", ["error": "\(error)"]) }
    }

    /// Another person's wake gets no sound and no call. The log keeps the score, never the audio.
    private func isUser(_ audio: [Float]) async -> Bool {
        guard let voiceprint else { return true }
        return await voiceprint.admits(audio) { [log] check in
            Task { @MainActor in
                log.record("voiceprint.check", ["mode": voiceprint.mode.rawValue, "score": check.score.map { "\($0)" } ?? "",
                                                "matches": "\(check.matches)", "ms": "\(Int(check.seconds * 1_000))",
                                                "error": check.error ?? ""])
            }
        }
    }

    /// During a conversation another wake is only speech.
    private func wokeUp(by audio: [Float]) async {
        guard voiceCall == nil, await isUser(audio), voiceCall == nil else { return }
        if let voiceLink, let dialVoiceDesk {
            let call = VoiceLinkCall(hub: liveAudio, configuration: voiceLink, player: VoiceLinkPlayer(), dial: dialVoiceDesk)
            voiceCall = Task { @MainActor in
                let began = ProcessInfo.processInfo.systemUptime
                var notes: [Double]? = WakeWordChime.end
                var outcome: [String: String]
                do {
                    let ending = try await call.run()
                    outcome = ["reason": ending.reason]
                    if !ending.wantsChime { notes = nil }
                } catch {
                    notes = WakeWordChime.failure
                    outcome = ["error": "\(error)"]
                }
                outcome["seconds"] = "\(Int(ProcessInfo.processInfo.systemUptime - began))"
                outcome["answerMs"] = call.answeredAfter.map { "\(Int($0 * 1_000))" } ?? ""
                log.record("voicelink.ended", outcome)
                if let notes {
                    closingChime = try? WakeWordChime(notes: notes)
                    closingChime?.play()
                }
                voiceCall = nil
                onVoiceCallEnded?()
            }
            try? await Task.sleep(for: Self.greetingPatience)
            guard voiceCall != nil, call.answeredAfter == nil else { return }
        }
        await playWakeChime()
    }

    /// Logs the live frames of the second after the chime started: about 50 with no discontinuity
    /// means capture never paused for it.
    private func playWakeChime() async {
        guard let wakeChime else { return }
        let before = liveAudio.snapshot
        let played = wakeChime.play()
        try? await Task.sleep(for: .seconds(1))
        let after = liveAudio.snapshot
        log.record("wakeword.chime", ["played": "\(played)", "frames": "\(after.frames - before.frames)",
                                      "discontinuities": "\(after.discontinuities - before.discontinuities)"])
    }

    // MARK: Lifecycle

    /// iOS only lets an app start recording in the foreground, so automatic start happens here.
    func foreground() async {
        await prepare()
        headsetName = route.connectedHeadsetName
        guard settings.device == .earphone, !settings.earphoneStoppedByUser else { return }
        if sessionID == nil { await begin() }
        else {
            retryAfter = 0
            evaluate(trigger: "foreground")
        }
        requestDelivery()
    }

    func start() async {
        settings.setEarphoneStoppedByUser(false)
        await prepare()
        await begin()
    }

    func stop() async {
        settings.setEarphoneStoppedByUser(true)
        await end()
    }

    func select(_ device: CaptureDevice) async {
        settings.select(device)
        if device == .earphone { await start() } else { await end() }
    }

    /// A process exit leaves epochs open; record them as interrupted and deliver what was sealed.
    private func prepare() async {
        guard !prepared else { return }
        do {
            _ = try await store.recoverInterruptedEpochs()
            _ = try await store.recover()
            try await delivery.bindReceiver()
            prepared = true
        } catch {
            status = .failed(String(localized: "耳机录音记录恢复失败：\(error.localizedDescription)"))
            return
        }
        requestDelivery()
    }

    private func begin() async {
        guard prepared, sessionID == nil else { return }
        status = .starting
        await onWillClaimAudioSession?()
        do {
            try await route.requestPermission()
            let id = UUID()
            try await store.saveIntent(.recording, sessionID: id)
            sessionID = id
        } catch {
            status = .failed(Self.describe(error))
            return
        }
        sealedSeconds = 0; savedSeconds = 0; target = nil; retryAfter = 0; consecutiveFailures = 0
        lastPoll = nil; otherAudioSeen = false; audioLost = false
        log.record("start", ["route": route.routeDescription])
        poll = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.evaluate() }
        }
        evaluate(trigger: "start")
        keepVoiceDeskReady()
    }

    /// A wake must find the network up. Starting it takes many seconds after the app was opened, so it
    /// is started here and checked for as long as the app listens.
    private func keepVoiceDeskReady() {
        guard let voiceLink, let dialVoiceDesk else { return }
        let readiness = deskReadiness ?? VoiceLinkReadiness(configuration: voiceLink, dial: dialVoiceDesk) { [weak self] check in
            guard let self else { return }
            log.record("voicelink.check", ["reason": check.reason.rawValue, "reached": "\(check.reached)", "ms": "\(Int(check.seconds * 1_000))"])
            if voiceCall == nil { onVoiceDeskChecked?() }
        }
        deskReadiness = readiness
        readiness.start()
    }

    private func end() async {
        guard let sessionID else { return }
        poll?.invalidate(); poll = nil
        deskReadiness?.stop()
        log.record("stop")
        await perform(waiting: { [self] in
            await finishEpoch(reason: .stopped)
            stopEngine()
            target = nil
            self.sessionID = nil
            status = .off
            endRecoveryTask()
            do {
                try await store.saveIntent(.stopped, sessionID: sessionID)
                try await route.deactivate()
            } catch { status = .failed(String(localized: "停止耳机录音时出错：\(error.localizedDescription)")) }
        })
        requestDelivery()
    }

    // MARK: In-app audio

    /// Acquires a unique audio-session yield lease (or caller-pinned `id` for idempotent re-entry).
    /// Any concurrent caller awaits the in-flight capture pause/engine shutdown before returning so
    /// playback never races a stopping HFP engine.
    @discardableResult
    func acquireAudioSessionLease(id leaseID: UUID = UUID()) async -> UUID {
        let wasYielded = !audioSessionLeases.isEmpty
        audioSessionLeases.insert(leaseID)
        await awaitYieldShutdown(wasAlreadyYielded: wasYielded)
        return leaseID
    }

    /// Releases a previously acquired lease and reclaims earphone capture only once all leases clear.
    func releaseAudioSessionLease(_ leaseID: UUID) {
        guard audioSessionLeases.remove(leaseID) != nil else { return }
        guard audioSessionLeases.isEmpty else { return }
        evaluate(trigger: "reclaim")
    }

    /// Recording playback and chat dictation reconfigure the shared session; capture steps aside until they end.
    /// Idempotent compatibility wrapper backed by a dedicated legacy lease ID.
    func yieldAudioSession() async {
        let wasYielded = !audioSessionLeases.isEmpty
        audioSessionLeases.insert(Self.legacyYieldLeaseID)
        await awaitYieldShutdown(wasAlreadyYielded: wasYielded)
    }

    func reclaimAudioSession() {
        releaseAudioSessionLease(Self.legacyYieldLeaseID)
    }

    private func awaitYieldShutdown(wasAlreadyYielded: Bool) async {
        if let activeYieldOperation {
            await activeYieldOperation.value
            return
        }
        guard !wasAlreadyYielded, sessionID != nil || onYieldShutdownForTesting != nil else { return }
        let testHook = onYieldShutdownForTesting
        let shutdown = Task { @MainActor [self] in
            if let testHook {
                await testHook()
                return
            }
            await perform(waiting: { [self] in
                await finishEpoch(reason: .paused)
                stopEngine()
                target = nil
            })
        }
        activeYieldOperation = shutdown
        await shutdown.value
        if activeYieldOperation == shutdown {
            activeYieldOperation = nil
        }
        if audioSessionLeases.isEmpty {
            evaluate(trigger: "reclaim")
        }
    }

    // MARK: Switching

    /// Polled while recording. Decides the target; switches run one at a time through `perform`.
    private func evaluate(trigger: String = "poll") {
        guard sessionID != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // Other audio plays at call quality until it is noticed, so a late poll is worth recording.
        if trigger == "poll" {
            if let lastPoll, now - lastPoll > Self.latePoll {
                log.record("poll.late", ["gapMs": "\(Int((now - lastPoll) * 1000))"])
                if now - lastPoll > Self.suspendedPoll { deskReadiness?.checkNow() }
            }
            lastPoll = now
        }
        let otherAudio = route.otherAudioPlaying
        if otherAudio { lastOtherAudio = now }
        if otherAudio != otherAudioSeen {
            otherAudioSeen = otherAudio
            log.record(otherAudio ? "otherAudio.started" : "otherAudio.stopped",
                       ["trigger": trigger, "busy": "\(pendingOperations > 0 || yielded)"])
        }
        guard !yielded, pendingOperations == 0 else { return }
        if route.gate.interruptionActive {
            status = .interrupted
            // `handle` still has to stop what the interruption cut off.
            if target != nil { return }
        }
        headsetName = route.connectedHeadsetName
        if target != nil, !audioRunning {
            // A route or configuration change stopped the engine without ending the stream.
            log.record("engine.stopped", ["route": route.routeDescription])
            perform { [self] in
                await finishEpoch(reason: .interrupted)
                stopEngine()
                target = nil
            }
            return
        }
        if silence != nil, now >= microphoneRetryAfter {
            perform { [self] in retryMicrophone() }
            return
        }
        guard now >= retryAfter else { return }
        let desired: Target
        if now - lastOtherAudio < Self.quietDelay { desired = .standby(.otherAudioPlaying) }
        else if headsetName == nil { desired = .standby(.headsetUnavailable) }
        else { desired = .headset }
        guard desired != target else { return }
        perform { [self] in await apply(desired) }
    }

    private func apply(_ desired: Target) async {
        guard sessionID != nil else { return }
        if case .standby(let reason) = desired, case .standby = target, route.mode == .standby {
            target = desired; status = reason
            return
        }
        let began = ProcessInfo.processInfo.systemUptime
        log.record("switch.begin", ["to": "\(desired)", "app": Self.appState, "route": route.routeDescription])
        beginRecoveryTask()
        // Input stops now; the encoder seals its last chunk while the route switches. Other audio
        // plays at call quality until A2DP returns, so the switch must not wait for the seal.
        let ending = endEpoch(reason: .paused)
        target = nil
        let standbyStatus: EarphoneCaptureStatus
        switch desired {
        case .standby(let reason): standbyStatus = reason
        case .headset:
            await ending?.value
            do {
                if try await !switchInPlace(to: .headset, start: launchEpoch) {
                    stopEngine()
                    try await route.configure(.headset)
                    try await launchEpoch()
                }
                target = .headset; status = .recording
                consecutiveFailures = 0
                switched(to: desired, since: began)
                return
            } catch {
                stopEngine()
                scheduleRetry(after: error, to: desired)
                standbyStatus = error as? EarphoneRouteError == .headsetUnavailable
                    ? .headsetUnavailable : failureStatus(error, pending: .starting)
            }
        }
        // Standby, or a failed headset switch: keep an unsaved input alive so the app is not suspended.
        do {
            if try await !switchInPlace(to: .standby, start: startUnsavedMicrophone) {
                stopEngine()
                try await route.configure(.standby)
                try await startKeepAlive()
            }
            target = .standby(standbyStatus)
            status = standbyStatus
            switched(to: .standby(standbyStatus), since: began)
            // Every switch still finishes its epoch before the next operation runs.
            await ending?.value
        } catch {
            await ending?.value
            stopEngine()
            audioLost = true
            scheduleRetry(after: error, to: .standby(standbyStatus), atMost: Self.longestSilentDelay)
            status = failureStatus(error, pending: standbyStatus)
        }
    }

    /// Changes the route while the outgoing audio still runs, so iOS has no gap in which to refuse the
    /// next start. Returns false when the session has to be deactivated first instead. In the foreground
    /// iOS does not refuse a start, and leaving HFP in place takes about a second longer, during which
    /// other audio stays at call quality.
    private func switchInPlace(to mode: EarphoneRouteMode, start: () async throws -> Void) async throws -> Bool {
        guard audioRunning, route.gate.sessionActive,
              mode == .headset || UIApplication.shared.applicationState == .background else { return false }
        let began = ProcessInfo.processInfo.systemUptime
        let outgoing = engine, outgoingSilence = silence
        func record(_ event: String, _ fields: [String: String] = [:]) {
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - began) * 1000)
            log.record(event, fields.merging(["to": "\(mode)", "ms": "\(elapsed)", "app": Self.appState,
                                              "route": route.routeDescription]) { $1 })
        }
        do {
            try await route.configure(mode, inPlace: true)
            try await start()
        } catch {
            record("switch.inPlaceRefused", ["error": EarphoneCaptureLog.describe(error)])
            // Deactivating first would not make a missing earphone appear.
            if error as? EarphoneRouteError == .headsetUnavailable { throw error }
            return false
        }
        outgoing?.stop()
        outgoingSilence?.stop()
        silence = nil
        record("switch.inPlace")
        return true
    }

    /// iOS refuses audio changes mostly in the background, so the log says where a switch happened.
    private static var appState: String {
        switch UIApplication.shared.applicationState {
        case .active: "active"
        case .inactive: "inactive"
        case .background: "background"
        @unknown default: "unknown"
        }
    }

    /// Keeps showing the state being switched to until the failure has repeated.
    private func failureStatus(_ error: any Error, pending: EarphoneCaptureStatus) -> EarphoneCaptureStatus {
        if route.gate.interruptionActive { return .interrupted }
        return consecutiveFailures < Self.failuresBeforeError ? pending : .failed(Self.describe(error))
    }

    private func switched(to target: Target, since began: TimeInterval) {
        endRecoveryTask()
        if audioLost {
            // The failures so far say nothing about the headset now that audio runs again.
            audioLost = false
            retrySoon(after: Self.retryDelays[0])
        }
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - began) * 1000)
        log.record("switch.done", ["to": "\(target)", "ms": "\(elapsed)", "route": route.routeDescription])
    }

    private func retrySoon(after delay: TimeInterval) {
        consecutiveFailures = 0
        retryAfter = min(retryAfter, ProcessInfo.processInfo.systemUptime + delay)
    }

    private func scheduleRetry(after error: any Error, to target: Target, atMost longest: TimeInterval = .infinity) {
        let delay = min(longest, Self.retryDelays[min(consecutiveFailures, Self.retryDelays.count - 1)])
        consecutiveFailures += 1
        retryAfter = ProcessInfo.processInfo.systemUptime + delay
        log.record("switch.failed", ["to": "\(target)", "error": EarphoneCaptureLog.describe(error),
                                     "retryIn": "\(Int(delay))", "app": Self.appState,
                                     "step": route.mode == nil ? "session" : "engine",
                                     "route": route.routeDescription])
    }

    private func beginRecoveryTask() {
        guard recoveryTask == .invalid else { return }
        recoveryTask = UIApplication.shared.beginBackgroundTask(withName: "Restart earphone capture") { [weak self] in
            MainActor.assumeIsolated {
                self?.log.record("recovery.expired")
                self?.endRecoveryTask()
            }
        }
    }

    private func endRecoveryTask() {
        guard recoveryTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(recoveryTask)
        recoveryTask = .invalid
    }

    /// Recovery never waits for iOS to announce the end of an interruption, because that notice can stay
    /// away for good. The poll keeps trying, and the notice only makes the next attempt come sooner.
    private func handle(_ event: EarphoneRouteEvent) {
        guard sessionID != nil else { return }
        log.record("audio.event", ["kind": "\(event)"])
        // Hurrying after this advice would keep hammering a session that iOS refuses.
        if event == .resumptionRecommended(shouldResume: false) { return }
        if !yielded { beginRecoveryTask() }
        perform { [self] in
            // A notice can arrive in the middle of a switch that then succeeds; that audio is good.
            guard route.gate.interruptionActive || !audioRunning else { return endRecoveryTask() }
            await finishEpoch(reason: .interrupted)
            stopEngine()
            target = nil
            audioLost = true
            if event == .interruptionBegan {
                retryAfter = ProcessInfo.processInfo.systemUptime + Self.retryDelays[0]
            } else {
                retrySoon(after: Self.pollInterval)
            }
        }
    }

    /// Serializes every session and engine change; the poll skips while one is pending.
    private func perform(_ body: @escaping @MainActor () async -> Void) {
        let previous = operation
        pendingOperations += 1
        operation = Task { @MainActor [weak self] in
            await previous?.value
            await body()
            self?.pendingOperations -= 1
        }
    }

    private func perform(waiting body: @escaping @MainActor () async -> Void) async {
        perform(body)
        await operation?.value
    }

    // MARK: Capture

    private func launchEpoch() async throws {
        guard let sessionID else { throw CancellationError() }
        let epochID = UUID()
        try await store.beginEpoch(sessionID: sessionID, epochID: epochID, sourceDeviceID: deviceID)
        let engine = AudioCaptureEngine()
        let gate = route.gate
        let input: AudioCaptureInput
        do { input = try engine.start(inputAllowed: { gate.allowsInput() }, live: liveAudio) }
        catch {
            try await store.recordEpochInterruption(sessionID: sessionID, epochID: epochID,
                                                    sourceDeviceID: deviceID, reason: .failed)
            throw error
        }
        self.engine = engine
        log.record("epoch.started", ["inputHz": "\(Int(input.sampleRate))", "route": route.routeDescription])
        epochFrames = 0
        let directory = encoderDirectory.appendingPathComponent(sessionID.uuidString).appendingPathComponent(epochID.uuidString)
        let store = store, device = deviceID, build = sourceBuild
        let worker = Task.detached(priority: .userInitiated) { [weak self] in
            try await CaptureEncoder.run(input: input, directory: directory, sessionID: sessionID,
                                         epochID: epochID, sourceDeviceID: device, sourceBuild: build,
                                         sourceKind: .phone, store: store) { progress in
                // Never make the encoder wait for the main actor.
                Task { @MainActor in self?.received(progress, epochID: epochID) }
            }
        }
        epoch = Epoch(sessionID: sessionID, id: epochID, worker: worker)
        Task { @MainActor [weak self] in
            let result = await worker.result
            self?.workerFinished(result, epochID: epochID)
        }
    }

    private func received(_ progress: CaptureProgress, epochID: UUID) {
        guard epoch?.id == epochID else { return }
        epochFrames = max(epochFrames, progress.frames)
        savedSeconds = sealedSeconds + Double(epochFrames) / AACSegmentWriter.sampleRate
        if progress.sealedChunkID != nil { requestDelivery() }
    }

    /// The stream ended on its own: the earphone left, a call took the session, or encoding failed.
    private func workerFinished(_ result: Result<Int64, any Error>, epochID: UUID) {
        guard let epoch, epoch.id == epochID else { return }
        perform { [self] in
            guard self.epoch?.id == epochID else { return }
            self.epoch = nil
            stopEngine()
            target = nil
            await recordEnd(of: epoch, result: result, reason: .interrupted, observedFrames: epochFrames)
        }
    }

    private func finishEpoch(reason: CaptureEndReason) async {
        let ending = endEpoch(reason: reason)
        engine?.stop()
        await ending?.value
    }

    /// Ends input at once but leaves the engine to the caller; the returned task seals the last chunk and
    /// records the epoch end.
    private func endEpoch(reason: CaptureEndReason) -> Task<Void, Never>? {
        guard let epoch else { return nil }
        self.epoch = nil
        engine?.finishInput()
        let frames = epochFrames
        return Task { @MainActor [self] in
            let result = await epoch.worker.result
            await recordEnd(of: epoch, result: result, reason: reason, observedFrames: frames)
        }
    }

    private func recordEnd(of epoch: Epoch, result: Result<Int64, any Error>, reason: CaptureEndReason,
                           observedFrames: Int64) async {
        let live = liveAudio.snapshot
        log.record("live.stats", ["frames": "\(live.frames)", "discontinuities": "\(live.discontinuities)",
                                  "droppedBlocks": "\(live.droppedBlocks)", "subscribers": "\(live.subscribers)"])
        do {
            switch result {
            case .success(let frames):
                try await store.recordEpochEnded(CaptureEpochEnded(sessionID: epoch.sessionID, epochID: epoch.id,
                    sourceDeviceID: deviceID, endFrame: frames, reason: reason))
            case .failure(let error):
                if case RecordingError.deletedSession(let id) = error, id == epoch.sessionID { break }
                let routeEnded = error as? AudioCaptureError == .unexpectedInputRoute
                try await store.recordEpochInterruption(sessionID: epoch.sessionID, epochID: epoch.id,
                    sourceDeviceID: deviceID, lastObservedFrame: observedFrames, reason: routeEnded ? .interrupted : .failed)
                log.record("epoch.ended", ["error": EarphoneCaptureLog.describe(error), "frames": "\(observedFrames)"])
                if !routeEnded {
                    status = .failed(Self.describe(error))
                    scheduleRetry(after: error, to: .headset)
                }
            }
            sealedSeconds = try await store.sealedDuration(sessionID: epoch.sessionID)
            savedSeconds = sealedSeconds
        } catch RecordingError.deletedSession(let id) where id == epoch.sessionID {
        } catch { status = .failed(String(localized: "耳机录音结束记录未保存：\(error.localizedDescription)")) }
        requestDelivery()
    }

    private var audioRunning: Bool { engine?.isRunning == true || silence?.isRunning == true }

    /// The built-in microphone cannot always start in the background, for example while another app is
    /// recording. Silence then keeps the app alive. iOS refuses the microphone for good once it has been
    /// off for a while in the background, so it gets several attempts first.
    private func startKeepAlive() async throws {
        for attempt in 1...Self.microphoneAttempts {
            do { return try startUnsavedMicrophone() }
            catch {
                if attempt < Self.microphoneAttempts {
                    try await Task.sleep(for: Self.microphoneAttemptGap)
                    continue
                }
                let silence = SilentPlayback()
                do { try silence.start() }
                catch let silenceError {
                    log.record("keepAlive.silenceFailed", ["error": EarphoneCaptureLog.describe(silenceError)])
                    throw error
                }
                self.silence = silence
                microphoneRetryAfter = ProcessInfo.processInfo.systemUptime + Self.microphoneRetryDelay
                log.record("keepAlive.silence", ["error": EarphoneCaptureLog.describe(error)])
            }
        }
    }

    /// Runs next to the silence, which stops only once the microphone is back.
    private func retryMicrophone() {
        microphoneRetryAfter = ProcessInfo.processInfo.systemUptime + Self.microphoneRetryDelay
        guard let silence, (try? startUnsavedMicrophone()) != nil else { return }
        silence.stop()
        self.silence = nil
        log.record("keepAlive.microphone")
        retrySoon(after: 0)
    }

    private func startUnsavedMicrophone() throws {
        let engine = AudioCaptureEngine()
        let input = try engine.start()
        self.engine = engine
        // Samples are discarded by design. If the engine stops, the poll sees it and switches again.
        keepAliveDrain = Task.detached {
            do { for try await _ in input.blocks {} } catch {}
        }
    }

    private func stopEngine() {
        engine?.stop()
        engine = nil
        keepAliveDrain = nil
        silence?.stop()
        silence = nil
    }

    // MARK: Delivery

    func requestDelivery() {
        deliveryRequested = true
        guard prepared, !delivering else { return }
        delivering = true
        Task { @MainActor in
            defer { delivering = false }
            while deliveryRequested {
                deliveryRequested = false
                do {
                    let result = try await delivery.deliver(capturingSessionID: sessionID)
                    deliveryFailure = nil
                    if let deleted = result.deletionAwaitingStop { restartSession(afterDeleting: deleted) }
                    if result.changed { await onDelivered?(result.chunkIDs) }
                } catch {
                    // The ledger keeps everything; the next sealed chunk or foreground retries.
                    deliveryFailure = String(localized: "耳机录音尚未存入资料库：\(error.localizedDescription)")
                    log.record("delivery.failed", ["error": EarphoneCaptureLog.describe(error)])
                    return
                }
            }
        }
    }

    /// Deleting the session being recorded stops it first, then recording continues in a new session.
    private func restartSession(afterDeleting deleted: UUID) {
        perform { [self] in
            guard sessionID == deleted else { return }
            await finishEpoch(reason: .stopped)
            stopEngine()
            target = nil
            let next = UUID()
            do {
                try await store.saveIntent(.recording, sessionID: next)
                sessionID = next
                sealedSeconds = 0; savedSeconds = 0
            } catch {
                sessionID = nil
                poll?.invalidate(); poll = nil
                status = .failed(Self.describe(error))
            }
            requestDelivery()
        }
    }

    private static func describe(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}

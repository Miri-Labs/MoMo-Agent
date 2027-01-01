import AVFoundation
import SwiftUI
import MoMoAgentClient

/// Shared serialized AVAudioSession & AAC recorder helper for voiceprint enrollment
/// (used by both `PhoneConnectionFlow` and `VoiceprintOnboardingView`).
enum VoiceprintRecordingSession {
    private static let queue = DispatchQueue(label: "com.momoagent.ios.voiceprint-audio")

    static func activate() async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    let session = AVAudioSession.sharedInstance()
                    try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetoothHFP])
                    try session.setActive(true)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func deactivate() async {
        await withCheckedContinuation { continuation in
            queue.async {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                continuation.resume()
            }
        }
    }

    static func startRecorder(prefix: String) throws -> (recorder: AVAudioRecorder, url: URL)? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
        ]
        let rec = try AVAudioRecorder(url: url, settings: settings)
        rec.isMeteringEnabled = true
        guard rec.record() else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return (rec, url)
    }

    static func enrollSample(
        data: Data,
        client: AgentClient,
        targetProfile: VoiceprintProfile? = nil
    ) async throws -> VoiceprintSampleEnrollResponse {
        let target: VoiceprintProfile
        if let explicit = targetProfile {
            target = explicit
        } else {
            let existing = try await client.voiceprintProfiles()
            if let found = existing.first(where: \.isOwner) {
                target = found
            } else {
                target = try await client.createVoiceprintProfile(name: "我", isOwner: true)
            }
        }
        return try await client.enrollVoiceprintSample(
            profileID: target.id,
            audioData: data,
            filename: "iphone-mic.m4a",
            sourceDevice: "iphone_mic"
        )
    }
}

/// Minimal handle over `AVAudioRecorder` so capture lifecycle tests can drive real
/// start/stop/interruption concurrency without touching hardware audio devices.
protocol VoiceprintRecorderHandle: AnyObject {
    var isRecording: Bool { get }
    var currentTime: TimeInterval { get }
    func updateMeters()
    func averagePower(forChannel channelNumber: Int) -> Float
    func stop()
}

extension AVAudioRecorder: VoiceprintRecorderHandle {}

/// Single-phase state machine for voiceprint capture, deactivation, and Mac enrollment
/// shared by `PhoneConnectionFlow` and `VoiceprintOnboardingView`.
/// Enforces atomic `.recording -> .uploading` transitions before suspending on audio-session
/// deactivation so UI stages never bounce to ready and re-entrant starts cannot race.
@MainActor @Observable
final class VoiceprintCaptureController {
    enum Phase: Equatable, Sendable {
        case idle
        case starting
        case recording
        case uploading
    }

    struct ActiveRecording {
        let recorder: any VoiceprintRecorderHandle
        let url: URL
    }

    struct Hooks {
        var requestPermission: @MainActor () async -> Bool = {
            await AVAudioApplication.requestRecordPermission()
        }
        var activate: () async throws -> Void = {
            try await VoiceprintRecordingSession.activate()
        }
        var deactivate: () async -> Void = {
            await VoiceprintRecordingSession.deactivate()
        }
        var startRecorder: (String) throws -> ActiveRecording? = { prefix in
            guard let started = try VoiceprintRecordingSession.startRecorder(prefix: prefix) else { return nil }
            return ActiveRecording(recorder: started.recorder, url: started.url)
        }
        var sleep: @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    }

    private(set) var phase: Phase = .idle
    private(set) var elapsed: Double = 0
    private(set) var level: Double = 0
    private(set) var permissionDenied = false
    var error: String?

    var isStarting: Bool { phase == .starting }
    var isRecording: Bool { phase == .recording }
    var isUploading: Bool { phase == .uploading }
    var hasActiveAudio: Bool { phase == .starting || phase == .recording || audioLeaseID != nil }

    @ObservationIgnored private let hooks: Hooks
    @ObservationIgnored private var isDismissed = false
    @ObservationIgnored private var activeRecording: ActiveRecording?
    @ObservationIgnored private var meterTask: Task<Void, Never>?
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var activeTaskID: UUID?
    @ObservationIgnored private var audioLeaseID: UUID?
    @ObservationIgnored private var leaseReleaser: (@MainActor (UUID) -> Void)?

    init(hooks: Hooks = Hooks()) {
        self.hooks = hooks
    }

    func prepareForAppear() {
        isDismissed = false
    }

    func clearPermissionDenied() {
        permissionDenied = false
    }

    func dismiss() {
        isDismissed = true
        interrupt(message: nil)
    }

    @discardableResult
    func start(
        prefix: String,
        acquireLease: @escaping @MainActor () async -> UUID? = { nil },
        releaseLease: @escaping @MainActor (UUID) -> Void = { _ in },
        permissionDeniedMessage: String? = nil,
        onMeterTick: @escaping @MainActor (_ powerDB: Double, _ elapsed: Double) -> Double = { _, _ in 0 }
    ) -> Task<Void, Never>? {
        guard phase == .idle, !isDismissed else { return nil }
        phase = .starting
        error = nil
        permissionDenied = false
        elapsed = 0
        level = 0
        let taskID = UUID()
        activeTaskID = taskID
        let hooks = self.hooks

        let task = Task { @MainActor [weak self] in
            defer {
                if let self, self.activeTaskID == taskID {
                    self.activeTask = nil
                    self.activeTaskID = nil
                    if self.phase == .starting {
                        self.phase = .idle
                    }
                }
            }

            guard let self, self.activeTaskID == taskID, !self.isDismissed, !Task.isCancelled else { return }
            let granted = await hooks.requestPermission()
            guard self.activeTaskID == taskID, !self.isDismissed, !Task.isCancelled else { return }
            guard granted else {
                self.permissionDenied = true
                if let permissionDeniedMessage { self.error = permissionDeniedMessage }
                return
            }

            let acquired = await acquireLease()
            guard self.activeTaskID == taskID, !self.isDismissed, !Task.isCancelled else {
                if let acquired { releaseLease(acquired) }
                return
            }
            self.audioLeaseID = acquired
            self.leaseReleaser = releaseLease

            @MainActor
            func teardownAfterStartFailure() async {
                await hooks.deactivate()
                if let acquired {
                    if self.audioLeaseID == acquired {
                        self.audioLeaseID = nil
                        self.leaseReleaser = nil
                    }
                    releaseLease(acquired)
                }
            }

            do {
                try await hooks.activate()
                guard self.activeTaskID == taskID, !self.isDismissed, !Task.isCancelled else {
                    await teardownAfterStartFailure()
                    return
                }
                guard let started = try hooks.startRecorder(prefix) else {
                    await teardownAfterStartFailure()
                    self.error = String(localized: "无法启动录音，请重试。")
                    return
                }
                self.activeRecording = started
                self.elapsed = 0
                self.level = 0
                self.phase = .recording
                self.startMetering(onMeterTick: onMeterTick)
            } catch {
                await teardownAfterStartFailure()
                if self.activeTaskID == taskID, !self.isDismissed, !Task.isCancelled {
                    self.error = error.localizedDescription
                }
            }
        }
        activeTask = task
        return task
    }

    @discardableResult
    func stopAndEnroll<Result>(
        enroll: ((Data) async throws -> Result)?,
        onSuccess: @escaping @MainActor (Result) -> Void
    ) -> Task<Void, Never>? {
        guard phase == .recording, let active = activeRecording else { return nil }
        meterTask?.cancel()
        meterTask = nil
        activeRecording = nil
        active.recorder.stop()
        let leaseToRelease = audioLeaseID
        audioLeaseID = nil
        let releaseLease = leaseReleaser
        leaseReleaser = nil

        phase = .uploading
        error = nil
        level = 0

        let taskID = UUID()
        activeTaskID = taskID
        let hooks = self.hooks
        let task = Task { @MainActor [weak self] in
            defer {
                try? FileManager.default.removeItem(at: active.url)
                if let self, self.activeTaskID == taskID {
                    self.activeTask = nil
                    self.activeTaskID = nil
                    if self.phase == .uploading {
                        self.phase = .idle
                    }
                }
            }

            await hooks.deactivate()
            if let leaseToRelease { releaseLease?(leaseToRelease) }

            guard let self, !self.isDismissed, !Task.isCancelled else { return }
            guard let enroll else {
                self.error = String(localized: "未连接到 Mac。")
                return
            }
            guard let data = try? Data(contentsOf: active.url), !data.isEmpty else {
                self.error = String(localized: "未录到声音，请重试。")
                return
            }

            do {
                let enrolled = try await enroll(data)
                guard !self.isDismissed, !Task.isCancelled else { return }
                onSuccess(enrolled)
            } catch is CancellationError {
                return
            } catch {
                if !self.isDismissed, !Task.isCancelled {
                    self.error = error.localizedDescription
                }
            }
        }
        activeTask = task
        return task
    }

    func interrupt(message: String?) {
        let wasLifecycleTaskActive = phase == .starting || phase == .uploading
        activeTask?.cancel()
        meterTask?.cancel()
        meterTask = nil
        level = 0

        let stopped = activeRecording
        activeRecording = nil
        stopped?.recorder.stop()
        if let url = stopped?.url {
            try? FileManager.default.removeItem(at: url)
        }
        if let message { error = message }

        // When `start` or `stopAndEnroll` is suspended inside permission/lease/activation/deactivation,
        // let its own cancellation unwind deactivate the audio session, release any lease, and reset
        // `phase` to `.idle` in order so a new recording never races an in-flight teardown.
        guard !wasLifecycleTaskActive else { return }

        phase = .idle
        let leaseToRelease = audioLeaseID
        audioLeaseID = nil
        let releaseLease = leaseReleaser
        leaseReleaser = nil
        if stopped != nil {
            let hooks = self.hooks
            Task { @MainActor in
                await hooks.deactivate()
                if let leaseToRelease { releaseLease?(leaseToRelease) }
            }
        } else if let leaseToRelease {
            releaseLease?(leaseToRelease)
        }
    }

    private func startMetering(
        onMeterTick: @escaping @MainActor (_ powerDB: Double, _ elapsed: Double) -> Double
    ) {
        meterTask?.cancel()
        let hooks = self.hooks
        meterTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await hooks.sleep(.milliseconds(80))
                guard !Task.isCancelled, let self, let recorder = self.activeRecording?.recorder else { return }
                guard recorder.isRecording else {
                    if self.phase == .recording {
                        self.interrupt(message: String(localized: "录音已中断，请重试。"))
                    }
                    return
                }
                recorder.updateMeters()
                let power = Double(recorder.averagePower(forChannel: 0))
                self.elapsed = recorder.currentTime
                let nextLevel = onMeterTick(power, recorder.currentTime)
                guard self.phase == .recording else { return }
                self.level = nextLevel
            }
        }
    }
}

/// Minimal AI-native voice onboarding: one sentence, one pulsing mic orb, zero clutter.
struct VoiceprintOnboardingView: View {
    let remoteAgent: PhoneRemoteAgent
    var targetProfile: VoiceprintProfile? = nil
    var acquireAudioSessionLease: (() async -> UUID?)? = nil
    var releaseAudioSessionLease: ((UUID) -> Void)? = nil
    let onFinish: () -> Void
    var onSkip: (() -> Void)? = nil

    @Environment(EarphoneCaptureRuntime.self) private var earphone: EarphoneCaptureRuntime?
    @Environment(\.scenePhase) private var scenePhase
    @State private var voice = VoiceprintCaptureController()
    @State private var completedSamples = 0

    private var isForOtherPerson: Bool {
        if let targetProfile, !targetProfile.isOwner { return true }
        return false
    }

    private var headingText: String {
        if completedSamples > 0 {
            if let targetProfile, !targetProfile.isOwner {
                return String(localized: "已记住「\(targetProfile.name)」的声音")
            }
            return String(localized: "已记住你的声音")
        }
        if let targetProfile, !targetProfile.isOwner {
            return String(localized: "让「\(targetProfile.name)」读出这句话")
        }
        return String(localized: "读出这句话")
    }

    private var currentPrompt: String {
        if let targetProfile, !targetProfile.isOwner {
            return String(localized: "你好，我是\(targetProfile.name)，今天我们来聊聊接下来的安排。")
        }
        return prompts[min(completedSamples, prompts.count - 1)]
    }

    private var prompts: [String] {
        [
            String(localized: "你好，我是这台设备的主人，今天来聊聊接下来的安排。"),
            String(localized: "平时我会用手表和耳机随手记下想法，希望你一眼认出我的声音。")
        ]
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            VStack(spacing: 28) {
                Text(headingText)
                    .phoneText(.heading)

                Text("“\(currentPrompt)”")
                    .font(.title3.weight(.regular))
                    .lineSpacing(5)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 20)
                    .frame(maxWidth: .infinity)
                    .background(MoMoPalette.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(MoMoPalette.line, lineWidth: 0.75)
                    }

                // Pulsing live voice orb
                VStack(spacing: 14) {
                    Button {
                        if voice.isRecording {
                            triggerStopAndEnroll()
                        } else {
                            startRecording()
                        }
                    } label: {
                        ZStack {
                            Circle()
                                .fill((voice.isRecording ? MoMoPalette.failure : (completedSamples > 0 ? MoMoPalette.success : MoMoPalette.ink)).opacity(voice.isRecording ? 0.14 : 0.06))
                                .frame(width: 92 + CGFloat(voice.level) * 44, height: 92 + CGFloat(voice.level) * 44)
                                .animation(.easeOut(duration: 0.1), value: voice.level)
                            Circle()
                                .fill(voice.isRecording ? MoMoPalette.failure : (completedSamples > 0 ? MoMoPalette.success : MoMoPalette.ink))
                                .frame(width: 76, height: 76)
                            if voice.isUploading {
                                ProgressView().tint(.white)
                            } else {
                                Image(systemName: voice.isRecording ? "stop.fill" : (completedSamples > 0 ? "checkmark" : "mic.fill"))
                                    .font(.system(size: 26, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                        }
                        .frame(width: 140, height: 140)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(voice.isUploading || voice.isStarting || (voice.isRecording && voice.elapsed < 2.2))
                    .accessibilityLabel(voice.isRecording ? "停止录音" : "开始录音")
                    .accessibilityIdentifier(voice.isRecording ? "voiceprint.onboarding.stop" : "voiceprint.onboarding.record")

                    if voice.isRecording {
                        Text(String(format: "%.1fs", voice.elapsed))
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(MoMoPalette.muted)
                    } else if voice.isUploading {
                        Text("学习声纹中…")
                            .font(.footnote)
                            .foregroundStyle(MoMoPalette.muted)
                    } else if let error = voice.error {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(MoMoPalette.failure)
                            .multilineTextAlignment(.center)
                    } else {
                        Text(" ")
                            .font(.footnote)
                    }
                }
            }
            .padding(.horizontal, 28)
            .frame(maxWidth: 440)

            Spacer()

            VStack(spacing: 8) {
                if completedSamples > 0 {
                    Button("完成", action: onFinish)
                        .buttonStyle(ClientPrimaryButton())
                        .accessibilityIdentifier("voiceprint.onboarding.done")
                } else if let onSkip {
                    Button("跳过") {
                        voice.dismiss()
                        onSkip()
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(MoMoPalette.muted)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("voiceprint.onboarding.skip")
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 28)
            .frame(maxWidth: 440)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .phonePageSurface()
        .onAppear { voice.prepareForAppear() }
        .onDisappear { voice.dismiss() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active, voice.hasActiveAudio {
                voice.interrupt(message: nil)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began,
                  voice.isRecording || voice.isStarting else { return }
            voice.interrupt(message: String(localized: "录音已中断，请重试。"))
        }
    }

    private func startRecording() {
        voice.start(
            prefix: "momo-owner-enroll",
            acquireLease: {
                if let acquireAudioSessionLease { return await acquireAudioSessionLease() }
                return await earphone?.acquireAudioSessionLease()
            },
            releaseLease: { leaseID in
                if let releaseAudioSessionLease { releaseAudioSessionLease(leaseID) }
                else { earphone?.releaseAudioSessionLease(leaseID) }
            },
            permissionDeniedMessage: String(localized: "请在系统设置中允许麦克风权限。"),
            onMeterTick: { power, elapsed in
                if elapsed >= 30.0 {
                    triggerStopAndEnroll()
                }
                return max(0.0, min(1.0, (power + 50.0) / 50.0))
            }
        )
    }

    private func triggerStopAndEnroll() {
        let enrollAction: ((Data) async throws -> VoiceprintSampleEnrollResponse)? =
            remoteAgent.backendDataClient.map { client in
                { data in
                    try await VoiceprintRecordingSession.enrollSample(
                        data: data,
                        client: client,
                        targetProfile: targetProfile
                    )
                }
            }
        voice.stopAndEnroll(enroll: enrollAction) { res in
            remoteAgent.upsertCachedVoiceprintProfile(res.profile)
            completedSamples = res.profile.sampleCount
        }
    }
}

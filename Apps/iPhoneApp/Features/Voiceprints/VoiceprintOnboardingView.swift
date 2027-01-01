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
    @State private var recording = false
    @State private var elapsed: Double = 0
    @State private var level: Float = 0
    @State private var uploading = false
    @State private var completedSamples = 0
    @State private var error: String?
    @State private var recorder: AVAudioRecorder?
    @State private var recordingURL: URL?
    @State private var meterTask: Task<Void, Never>?
    @State private var startTask: Task<Void, Never>?
    @State private var enrollTask: Task<Void, Never>?
    @State private var starting = false
    @State private var isDismissed = false
    @State private var audioLeaseID: UUID?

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
                        if recording {
                            triggerStopAndEnroll()
                        } else {
                            startTask?.cancel()
                            startTask = Task { await startRecording() }
                        }
                    } label: {
                        ZStack {
                            Circle()
                                .fill((recording ? MoMoPalette.failure : (completedSamples > 0 ? MoMoPalette.success : MoMoPalette.ink)).opacity(recording ? 0.14 : 0.06))
                                .frame(width: 92 + CGFloat(level) * 44, height: 92 + CGFloat(level) * 44)
                                .animation(.easeOut(duration: 0.1), value: level)
                            Circle()
                                .fill(recording ? MoMoPalette.failure : (completedSamples > 0 ? MoMoPalette.success : MoMoPalette.ink))
                                .frame(width: 76, height: 76)
                            if uploading {
                                ProgressView().tint(.white)
                            } else {
                                Image(systemName: recording ? "stop.fill" : (completedSamples > 0 ? "checkmark" : "mic.fill"))
                                    .font(.system(size: 26, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                        }
                        .frame(width: 140, height: 140)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(uploading || starting || (recording && elapsed < 2.2))
                    .accessibilityLabel(recording ? "停止录音" : "开始录音")
                    .accessibilityIdentifier(recording ? "voiceprint.onboarding.stop" : "voiceprint.onboarding.record")

                    if recording {
                        Text(String(format: "%.1fs", elapsed))
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(MoMoPalette.muted)
                    } else if uploading {
                        Text("学习声纹中…")
                            .font(.footnote)
                            .foregroundStyle(MoMoPalette.muted)
                    } else if let error {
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
                        stopRecorderCleanup()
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
        .onAppear { isDismissed = false }
        .onDisappear { stopRecorderCleanup() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active, recording || starting || audioLeaseID != nil {
                handleUnexpectedInterruption(message: nil)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began,
                  recording || starting else { return }
            handleUnexpectedInterruption(message: String(localized: "录音已中断，请重试。"))
        }
    }

    private func acquireLeaseIfNeeded() async -> Bool {
        if audioLeaseID != nil { return !isDismissed && !Task.isCancelled }
        let acquired: UUID?
        if let acquireAudioSessionLease {
            acquired = await acquireAudioSessionLease()
        } else if let earphone {
            acquired = await earphone.acquireAudioSessionLease()
        } else {
            acquired = nil
        }
        if isDismissed || Task.isCancelled {
            if let acquired { releaseLease(acquired) }
            return false
        }
        audioLeaseID = acquired
        return true
    }

    private func releaseLease(_ leaseID: UUID) {
        if let releaseAudioSessionLease {
            releaseAudioSessionLease(leaseID)
        } else {
            earphone?.releaseAudioSessionLease(leaseID)
        }
    }

    private func releaseLeaseIfNeeded() {
        guard let leaseID = audioLeaseID else { return }
        audioLeaseID = nil
        releaseLease(leaseID)
    }

    private func startRecording() async {
        guard !starting, !recording, !isDismissed else { return }
        starting = true
        defer {
            starting = false
            startTask = nil
        }
        error = nil
        let granted = await AVAudioApplication.requestRecordPermission()
        guard !isDismissed, !Task.isCancelled else { return }
        guard granted else {
            error = String(localized: "请在系统设置中允许麦克风权限。")
            return
        }
        guard await acquireLeaseIfNeeded() else { return }
        do {
            try await VoiceprintRecordingSession.activate()
            guard !isDismissed, !Task.isCancelled else {
                await VoiceprintRecordingSession.deactivate()
                releaseLeaseIfNeeded()
                return
            }
            guard let started = try VoiceprintRecordingSession.startRecorder(prefix: "momo-owner-enroll") else {
                await VoiceprintRecordingSession.deactivate()
                releaseLeaseIfNeeded()
                error = String(localized: "无法启动录音，请重试。")
                return
            }
            self.recorder = started.recorder
            self.recordingURL = started.url
            self.elapsed = 0
            self.recording = true
            self.meterTask?.cancel()
            self.meterTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(80))
                    guard !Task.isCancelled else { return }
                    guard let r = self.recorder else { return }
                    guard r.isRecording else {
                        if self.recording {
                            self.handleUnexpectedInterruption(message: String(localized: "录音已中断，请重试。"))
                        }
                        return
                    }
                    r.updateMeters()
                    self.level = max(0, min(1, (r.averagePower(forChannel: 0) + 50) / 50))
                    self.elapsed = r.currentTime
                    if r.currentTime >= 30.0 {
                        self.triggerStopAndEnroll()
                        return
                    }
                }
            }
        } catch {
            await VoiceprintRecordingSession.deactivate()
            releaseLeaseIfNeeded()
            self.error = error.localizedDescription
        }
    }

    private func triggerStopAndEnroll() {
        guard enrollTask == nil, !uploading, recorder != nil || recordingURL != nil else { return }
        enrollTask = Task { await stopAndEnroll() }
    }

    private func stopAndEnroll() async {
        defer { enrollTask = nil }
        meterTask?.cancel()
        meterTask = nil
        recorder?.stop()
        recorder = nil
        recording = false
        level = 0
        let url = recordingURL
        recordingURL = nil
        let leaseToRelease = audioLeaseID
        audioLeaseID = nil
        await VoiceprintRecordingSession.deactivate()
        if let leaseToRelease { releaseLease(leaseToRelease) }

        guard let url else { return }
        defer { try? FileManager.default.removeItem(at: url) }
        guard !isDismissed, !Task.isCancelled else { return }

        guard let client = remoteAgent.backendDataClient else {
            error = String(localized: "未连接到 Mac。")
            return
        }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            error = String(localized: "未录到声音，请重试。")
            return
        }

        uploading = true; error = nil
        defer { uploading = false }
        do {
            let res = try await VoiceprintRecordingSession.enrollSample(
                data: data,
                client: client,
                targetProfile: targetProfile
            )
            guard !isDismissed, !Task.isCancelled else { return }
            remoteAgent.upsertCachedVoiceprintProfile(res.profile)
            completedSamples = res.profile.sampleCount
        } catch is CancellationError {
            return
        } catch {
            if !isDismissed { self.error = error.localizedDescription }
        }
    }

    private func handleUnexpectedInterruption(message: String?) {
        startTask?.cancel()
        startTask = nil
        enrollTask?.cancel()
        enrollTask = nil
        let wasRecording = recorder != nil
        meterTask?.cancel()
        meterTask = nil
        recorder?.stop()
        recorder = nil
        recording = false
        level = 0
        if let url = recordingURL {
            try? FileManager.default.removeItem(at: url)
            recordingURL = nil
        }
        if let message {
            error = message
        }
        // When `startRecording()` is suspended inside permission/lease/activation, let its own
        // cancellation path deactivate the session and release `audioLeaseID` in order so we never
        // release the lease before `activate()` finishes and double-deactivate capture.
        guard !starting else { return }
        let leaseToRelease = audioLeaseID
        audioLeaseID = nil
        if wasRecording {
            Task { @MainActor in
                await VoiceprintRecordingSession.deactivate()
                if let leaseToRelease { releaseLease(leaseToRelease) }
            }
        } else if let leaseToRelease {
            releaseLease(leaseToRelease)
        }
    }

    private func stopRecorderCleanup() {
        isDismissed = true
        handleUnexpectedInterruption(message: nil)
    }
}

import AVFoundation
import SwiftUI
import UIKit
import MoMoAgentClient

/// Unified continuous paper-ink Onboarding & Mac Reconnection flow.
/// Keeps a single `OnboardingPresenceCanvas` and a single live `PersonalAgentSlot` mounted
/// across Welcome -> Connect Mac -> Voiceprint -> Device Selection for zero-flicker choreography.
struct PhoneConnectionFlow: View {
    enum Mode: Equatable, Sendable {
        case onboarding
        case reconnect
        case preview
    }

    @Bindable var agent: PhoneRemoteAgent
    var earphone: EarphoneCaptureRuntime? = nil
    var mode: Mode = .onboarding
    let finish: () -> Void

    /// Convenience initializer preserving existing reconnect call sites (`PhoneRemoteView`, `PhoneDesktopView`).
    init(
        agent: PhoneRemoteAgent,
        earphone: EarphoneCaptureRuntime? = nil,
        reconnecting: Bool = false,
        finish: @escaping () -> Void
    ) {
        self.agent = agent
        self.earphone = earphone
        self.mode = reconnecting ? .reconnect : .onboarding
        self.finish = finish
    }

    init(
        agent: PhoneRemoteAgent,
        earphone: EarphoneCaptureRuntime? = nil,
        mode: Mode,
        finish: @escaping () -> Void
    ) {
        self.agent = agent
        self.earphone = earphone
        self.mode = mode
        self.finish = finish
    }

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    // Connect Mac state
    @State private var initialGeneration: Int?
    @State private var networkPrepared = false
    @State private var login = TailnetLogin()
    @State private var scanning = false
    @State private var pairingRetryToken = 0
    @State private var showingConnMenu = false
    @State private var showingTerms = false

    // Preview-only local step progression (never mutates real agent/device state)
    @State private var previewStage: OnboardingVisualStage = .welcome

    // Voice enrollment state
    @State private var voiceRecording = false
    @State private var voiceStarting = false
    @State private var voiceUploading = false
    @State private var voiceDone = false
    @State private var voicePermissionDenied = false
    @State private var voiceElapsed: Double = 0
    @State private var voiceEnergy: Double = 0
    @State private var voiceProgress: Double = 0
    @State private var voiceError: String?
    @State private var recorder: AVAudioRecorder?
    @State private var recordingURL: URL?
    @State private var meterTask: Task<Void, Never>?
    @State private var voiceStartTask: Task<Void, Never>?
    @State private var voiceEnrollTask: Task<Void, Never>?
    @State private var audioLeaseID: UUID?
    @State private var isDismissed = false

    // Device selection state (Apple Watch default, no Bluetooth earphones)
    @State private var selectedDevice: CaptureDevice = .watch

    // Living MoMo expression / gesture & canvas ripple choreography
    @State private var activeGesture: PersonalAgentGesture?
    @State private var gestureToken = 0
    @State private var voiceSparkleActive = false
    @State private var lastSparkleUptime: TimeInterval = 0
    @State private var sparkleResetTask: Task<Void, Never>?
    @State private var stageGestureTask: Task<Void, Never>?
    @State private var rippleToken = 0
    @State private var rippleUsesLiveColor = false
    @State private var tapRippleToken = 0
    @State private var copyEpoch = 0

    // MARK: - Derived Stage & Expressions

    private var isStageVisualActive: Bool {
        !scanning && !showingConnMenu && !showingTerms
    }

    private var canScan: Bool {
        networkPrepared || agent.pairing.pending != nil || agent.tailnet.state == "Running"
    }

    private var isMacConnectedForFlow: Bool {
        Self.isConnectedForFlow(
            mode: mode,
            hasStore: agent.store != nil,
            hasPendingPairing: agent.pairing.pending != nil,
            completionGeneration: agent.pairing.completionGeneration,
            initialGeneration: initialGeneration
        )
    }

    private var receiptEnded: Bool {
        guard mode != .preview, let state = agent.pairing.receipt?.state else { return false }
        return ["rejected", "expired", "revoked"].contains(state)
    }

    private var visiblePairingFailure: String? {
        mode == .preview ? nil : agent.pairing.failure
    }

    private var visibleTailnetError: String? {
        mode == .preview ? nil : (login.error ?? agent.tailnet.message)
    }

    private var currentStage: OnboardingVisualStage {
        if mode == .preview { return previewStage }
        if mode == .reconnect { return currentConnectStage }
        switch agent.setupStep {
        case .welcome:
            return .welcome
        case .connect:
            return currentConnectStage
        case .voice:
            if voiceDone { return .voiceDone }
            if voiceUploading { return .voiceUploading }
            if voiceRecording { return .voiceListen }
            return .voiceReady
        case .device, .completed, .deferred:
            return .device
        }
    }

    private var currentConnectStage: OnboardingVisualStage {
        Self.resolveConnectStage(
            isConnectedForFlow: isMacConnectedForFlow,
            hasPendingPairing: agent.pairing.pending != nil,
            receiptState: agent.pairing.receipt?.state,
            hasPairingFailure: agent.pairing.failure != nil,
            isLoginBusy: login.busy,
            canScan: canScan
        )
    }

    private var momoExpression: PersonalAgentExpression {
        switch currentStage {
        case .welcome, .device:
            return .present
        case .connectLogin:
            return .thinking
        case .connectLogging, .connectContact, .connectVerify, .voiceUploading:
            return .connecting
        case .connectScan, .voiceReady:
            return .listening
        case .connectCode:
            return .working
        case .connectReady, .voiceDone:
            return .settled
        case .voiceListen:
            return voiceSparkleActive ? .speaking : .listening
        }
    }

    private var connectedRouteLabel: String {
        if mode == .preview { return String(localized: "Tailscale 私有直连") }
        switch agent.connection?.network {
        case "relay":
            return String(localized: "加密中继 · 端到端加密")
        case "tailscale":
            return String(localized: "Tailscale 私有直连")
        default:
            return String(localized: "自建服务器 · HTTPS 直连")
        }
    }

    private var pairingActivityID: String {
        "\(agent.pairing.pending?.invitation.invitationID.uuidString ?? "")-\(scenePhase)-\(pairingRetryToken)"
    }

    // MARK: - Body

    var body: some View {
        let stage = currentStage
        ZStack {
            OnboardingPresenceCanvas(
                stage: stage,
                voiceEnergy: voiceEnergy,
                rippleToken: rippleToken,
                rippleUsesLiveColor: rippleUsesLiveColor,
                tapRippleToken: tapRippleToken,
                active: isStageVisualActive
            )

            GeometryReader { viewport in
                let safeTop = viewport.safeAreaInsets.top
                let safeBottom = viewport.safeAreaInsets.bottom
                let fullHeight = viewport.size.height + safeTop + safeBottom
                let compact = fullHeight <= 740
                let avatarSize: CGFloat = compact ? 98 : 114

                ZStack {
                    momoHeroLayer(
                        stage: stage,
                        size: avatarSize,
                        width: viewport.size.width,
                        fullHeight: fullHeight,
                        safeTop: safeTop,
                        compact: compact
                    )

                    if stage.isCodeStage {
                        pairingCodeLayer(width: viewport.size.width, fullHeight: fullHeight, safeTop: safeTop, compact: compact)
                            .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    }

                    if stage == .connectReady {
                        connectedMacPill(width: viewport.size.width, fullHeight: fullHeight, safeTop: safeTop)
                            .transition(.opacity.combined(with: .offset(y: 8)))
                    }

                    if stage == .device {
                        deviceSelectionLayer(compact: compact)
                            .transition(.asymmetric(insertion: .opacity.combined(with: .offset(x: 22)), removal: .opacity))
                    }

                    if stage != .device {
                        editorialCopyLayer(stage: stage, compact: compact)
                    }

                    topBarLayer(stage: stage)
                    bottomCTALayer(stage: stage)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(reduceMotion ? nil : .timingCurve(0.22, 1, 0.36, 1, duration: 0.52), value: stage)
            }
        }
        .foregroundStyle(MoMoPalette.ink)
        .tint(MoMoPalette.ink)
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $scanning) {
            PairingScannerSheet(
                onScanned: { payload in
                    scanning = false
                    agent.pairing.scan(payload)
                },
                onCancel: { scanning = false }
            )
        }
        .sheet(isPresented: $showingConnMenu) {
            connectionOptionsSheet
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showingTerms) {
            NavigationStack {
                ContentSafetyPolicyView(dismissButtonTitle: "完成")
            }
        }
        .task {
            guard mode != .preview else { return }
            try? await agent.tailnet.start()
        }
        .task(id: pairingActivityID) {
            guard mode != .preview, scenePhase == .active else { return }
            await agent.pairing.resume(agent: agent, name: UIDevice.current.name)
        }
        .onAppear {
            isDismissed = false
            if initialGeneration == nil {
                initialGeneration = agent.pairing.completionGeneration
            }
            selectedDevice = earphone?.settings.device ?? .watch
            handleStageEntered(currentStage, isInitial: true)
        }
        .onChange(of: currentStage) { _, newStage in
            handleStageEntered(newStage, isInitial: false)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active, voiceRecording || voiceStarting || audioLeaseID != nil {
                handleVoiceInterruption(message: nil)
            } else if phase == .active, voicePermissionDenied, AVAudioApplication.shared.recordPermission != .denied {
                voicePermissionDenied = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began,
                  voiceRecording || voiceStarting else { return }
            handleVoiceInterruption(message: String(localized: "录音已中断，请重试。"))
        }
        .onDisappear {
            isDismissed = true
            login.cancel()
            sparkleResetTask?.cancel()
            stageGestureTask?.cancel()
            handleVoiceInterruption(message: nil)
        }
    }

    // MARK: - Living MoMo Anchor

    private func momoHeroLayer(
        stage: OnboardingVisualStage,
        size: CGFloat,
        width: CGFloat,
        fullHeight: CGFloat,
        safeTop: CGFloat,
        compact: Bool
    ) -> some View {
        let swayLift: CGFloat = (stage == .voiceListen && !reduceMotion)
            ? CGFloat(1.2 + voiceEnergy * 8.5 + sin(voiceElapsed * 3.3) * voiceEnergy * 3.2)
            : 0
        let swayRot: Double = (stage == .voiceListen && !reduceMotion)
            ? sin(voiceElapsed * 2.1) * (1.6 + voiceEnergy * 5.6)
            : 0
        let swayScaleY: CGFloat = (stage == .voiceListen && !reduceMotion)
            ? CGFloat(1.0 + (0.024 + sin(voiceElapsed * 4.4) * 0.024) * voiceEnergy)
            : 1.0
        let anchorY = fullHeight * stage.momoAnchorYRatio(compactHeight: compact) - safeTop
        let scale = stage.momoScale(compactHeight: compact)

        return PersonalAgentSlot(
            size: size,
            active: scenePhase == .active && stage != .device && isStageVisualActive,
            playful: true,
            expression: momoExpression,
            gesture: activeGesture,
            gestureToken: gestureToken,
            showsConnectingOrbit: false,
            action: {
                UIImpactFeedbackGenerator(style: .soft).impactOccurred()
                tapRippleToken &+= 1
            }
        )
        .scaleEffect(x: 2.0 - swayScaleY, y: swayScaleY)
        .rotationEffect(.degrees(swayRot))
        .offset(y: -swayLift)
        .scaleEffect(scale)
        .opacity(stage == .device ? 0 : 1)
        .allowsHitTesting(stage != .device)
        .position(x: width * 0.5, y: anchorY)
        .animation(reduceMotion ? nil : .timingCurve(0.22, 1, 0.36, 1, duration: 0.68), value: anchorY)
        .animation(reduceMotion ? nil : .timingCurve(0.22, 1, 0.36, 1, duration: 0.68), value: scale)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: voiceEnergy)
    }

    // MARK: - Top Whisper Bar

    private func topBarLayer(stage: OnboardingVisualStage) -> some View {
        VStack {
            HStack(spacing: 8) {
                if mode == .reconnect {
                    whisperPillButton(label: "取消", accessibilityID: "onboarding.reconnectCancel") {
                        login.cancel()
                        finish()
                    }
                }
                Spacer(minLength: 8)
                if stage == .voiceReady || stage == .voiceListen || stage == .voiceUploading {
                    whisperPillButton(label: "跳过", accessibilityID: "voiceprint.onboarding.skip") {
                        skipVoiceStep()
                    }
                }
                if stage.isSearchingMac || stage.isCodeStage {
                    whisperIconButton(systemImage: "ellipsis", size: 16, label: "更多连接方式", id: "onboarding.more") {
                        showingConnMenu = true
                    }
                }
                if mode == .preview {
                    whisperIconButton(systemImage: "xmark", size: 14, label: "关闭引导预览", id: "welcome.preview.close") {
                        finish()
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            Spacer()
        }
    }

    private func whisperPillButton(
        label: LocalizedStringKey,
        accessibilityID: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 13.5))
                .foregroundStyle(MoMoPalette.muted)
                .padding(.horizontal, 13)
                .frame(height: 36)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(MoMoPalette.line, lineWidth: 0.5))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(accessibilityID)
    }

    private func whisperIconButton(
        systemImage: String,
        size: CGFloat,
        label: LocalizedStringKey,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(MoMoPalette.muted)
                .frame(width: 36, height: 36)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(MoMoPalette.line, lineWidth: 0.5))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    // MARK: - Pairing Code & Connected Mac Pill

    private func pairingCodeLayer(width: CGFloat, fullHeight: CGFloat, safeTop: CGFloat, compact: Bool) -> some View {
        let rawCode = mode == .preview ? "482916" : (agent.pairing.receipt?.code ?? "")
        return Text(Self.formattedPairingCode(rawCode))
            .font(.system(size: compact ? 38 : 44, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .tracking(2.0)
            .foregroundStyle(MoMoPalette.ink)
            .textSelection(.enabled)
            .accessibilityIdentifier("remote.pairCode")
            .padding(.horizontal, 22)
            .padding(.vertical, 10)
            .overlay(alignment: .bottom) {
                LinearGradient(
                    colors: [.clear, MoMoPalette.borderStrong, .clear],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(height: 1)
                .padding(.horizontal, 36)
            }
            .position(x: width * 0.5, y: fullHeight * (compact ? 0.40 : 0.43) - safeTop)
    }

    private func connectedMacPill(width: CGFloat, fullHeight: CGFloat, safeTop: CGFloat) -> some View {
        HStack(spacing: 9) {
            Circle()
                .fill(MoMoPalette.liveDot)
                .frame(width: 7, height: 7)
                .overlay {
                    Circle()
                        .fill(MoMoPalette.liveDot.opacity(0.22))
                        .frame(width: 14, height: 14)
                }
            Text("Mac")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(MoMoPalette.ink)
            Text(connectedRouteLabel)
                .font(.system(size: 12.5))
                .foregroundStyle(MoMoPalette.muted)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(MoMoPalette.paper, in: Capsule())
        .overlay(Capsule().strokeBorder(MoMoPalette.line, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.04), radius: 10, x: 0, y: 4)
        .position(x: width * 0.5, y: fullHeight * 0.50 - safeTop)
    }

    // MARK: - Editorial Bottom-Left Copy (Acts 1–3)

    private func editorialCopyLayer(stage: OnboardingVisualStage, compact: Bool) -> some View {
        let bottomPadding: CGFloat = stage == .welcome ? (compact ? 112 : 130) : (compact ? 94 : 106)
        let headlineSize: CGFloat = compact ? 27 : 30

        return VStack {
            Spacer()
            VStack(alignment: .leading, spacing: 3) {
                copyContent(for: stage, headlineSize: headlineSize)
            }
            .id("\(stage)-\(copyEpoch)")
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.bottom, bottomPadding)
            .transition(.opacity.combined(with: .offset(y: 10)))
        }
        .allowsHitTesting(false)
    }

    private func editorialLine(_ text: LocalizedStringKey, size: CGFloat, soft: Bool = false, index: Int) -> some View {
        Text(text)
            .font(.system(size: size, weight: soft ? .medium : .semibold))
            .tracking(-size * 0.022)
            .foregroundStyle(soft ? MoMoPalette.muted : MoMoPalette.ink)
            .modifier(StaggeredEditorialEntrance(index: index, reduceMotion: reduceMotion))
    }

    private func editorialLineVerbatim(_ text: String, size: CGFloat, soft: Bool = false, index: Int) -> some View {
        Text(verbatim: text)
            .font(.system(size: size, weight: soft ? .medium : .semibold))
            .tracking(-size * 0.022)
            .foregroundStyle(soft ? MoMoPalette.muted : MoMoPalette.ink)
            .modifier(StaggeredEditorialEntrance(index: index, reduceMotion: reduceMotion))
    }

    private func editorialMeta(_ text: LocalizedStringKey, isError: Bool = false, index: Int) -> some View {
        Text(text)
            .font(.system(size: 14))
            .foregroundStyle(isError ? MoMoPalette.failure : MoMoPalette.muted)
            .lineSpacing(3)
            .padding(.top, 12)
            .modifier(StaggeredEditorialEntrance(index: index, reduceMotion: reduceMotion))
    }

    private func editorialError(_ text: String, index: Int, id: String? = nil) -> some View {
        Text(verbatim: text)
            .font(.system(size: 14))
            .foregroundStyle(MoMoPalette.failure)
            .lineSpacing(3)
            .padding(.top, 12)
            .accessibilityIdentifier(id ?? "")
            .modifier(StaggeredEditorialEntrance(index: index, reduceMotion: reduceMotion))
    }

    @ViewBuilder
    private func copyContent(for stage: OnboardingVisualStage, headlineSize: CGFloat) -> some View {
        switch stage {
        case .welcome:
            editorialLine("你好。", size: headlineSize, index: 0)
            HStack(spacing: 7) {
                Text("我是")
                inlineMoMoMark(size: headlineSize * 0.94)
                Text("MoMo。")
            }
            .font(.system(size: headlineSize, weight: .semibold))
            .tracking(-headlineSize * 0.022)
            .foregroundStyle(MoMoPalette.ink)
            .modifier(StaggeredEditorialEntrance(index: 1, reduceMotion: reduceMotion))
            editorialLine("让生活，", size: headlineSize, soft: true, index: 2)
            editorialLine("成为你的上下文。", size: headlineSize, soft: true, index: 3)

        case .connectLogin, .connectLogging:
            editorialLine("先连上你的 Mac。", size: headlineSize, index: 0)
            editorialLine("录音、转写与记忆，", size: headlineSize, soft: true, index: 1)
            editorialLine("只在本地为你留存。", size: headlineSize, soft: true, index: 2)
            if let error = visibleTailnetError {
                editorialError(error, index: 3)
            } else {
                editorialMeta("手机与 Mac 登录同一 Tailscale 账号即可私密直连", index: 3)
            }

        case .connectScan:
            editorialLine("扫一下 Mac 上的码。", size: headlineSize, index: 0)
            editorialLine("在 Mac 打开 设置 › 手机", size: headlineSize, soft: true, index: 1)
            if let failure = visiblePairingFailure {
                editorialError(failure, index: 2, id: "remote.pairingFailure")
            }

        case .connectContact:
            editorialLineVerbatim(
                visiblePairingFailure == nil ? String(localized: "正在联系你的 Mac。") : String(localized: "暂时未能连上 Mac。"),
                size: headlineSize,
                index: 0
            )
            editorialLine("请保持 Mac 处于唤醒状态", size: headlineSize, soft: true, index: 1)
            if let failure = visiblePairingFailure {
                editorialError(failure, index: 2, id: "remote.pairingFailure")
            }

        case .connectCode, .connectVerify:
            if receiptEnded {
                editorialLine("这次配对已结束。", size: headlineSize, index: 0)
                editorialLine("请在 Mac 刷新二维码后重扫", size: headlineSize, soft: true, index: 1)
            } else {
                editorialLine("核对两端数字。", size: headlineSize, index: 0)
                editorialLine("在 Mac 点击允许连接", size: headlineSize, soft: true, index: 1)
            }
            if let failure = visiblePairingFailure {
                editorialError(failure, index: 2, id: "remote.pairingFailure")
            }

        case .connectReady:
            editorialLineVerbatim(
                mode == .reconnect ? String(localized: "已重新连上 Mac。") : String(localized: "已连上你的 Mac。"),
                size: headlineSize,
                index: 0
            )
            editorialLineVerbatim(
                mode == .reconnect ? String(localized: "可以继续对话了。") : String(localized: "接下来，认识你的声音。"),
                size: headlineSize,
                soft: true,
                index: 1
            )

        case .voiceReady:
            editorialLine("让我认识你的声音。", size: headlineSize, index: 0)
            editorialLine("以后会议录音里，", size: headlineSize, soft: true, index: 1)
            editorialLine("一眼认出哪句是你。", size: headlineSize, soft: true, index: 2)
            if let voiceError {
                editorialError(voiceError, index: 3)
            } else if voicePermissionDenied {
                editorialMeta("请在系统设置中允许麦克风权限，或先跳过稍后在设置里录入", isError: true, index: 3)
            }

        case .voiceListen, .voiceUploading:
            HStack(spacing: 8) {
                LiveVoiceEqualizerGlyph(energy: stage == .voiceListen ? voiceEnergy : 0.15)
                    .frame(width: headlineSize * 0.84, height: headlineSize * 0.72)
                Text("跟我说说吧。")
            }
            .font(.system(size: headlineSize, weight: .semibold))
            .tracking(-headlineSize * 0.022)
            .foregroundStyle(MoMoPalette.ink)
            .modifier(StaggeredEditorialEntrance(index: 0, reduceMotion: reduceMotion))
            editorialLine("关于今天，", size: headlineSize, soft: true, index: 1)
            editorialLine("一个念头，", size: headlineSize, soft: true, index: 2)
            editorialLine("或者只是打个招呼。", size: headlineSize, soft: true, index: 3)
            HStack(spacing: 8) {
                PulsingListenDot(active: stage == .voiceListen)
                Text(stage == .voiceUploading ? String(localized: "正在学习你的声纹…") : String(localized: "正在聆听… 声音仅发往你的 Mac"))
                    .font(.system(size: 14))
                    .foregroundStyle(MoMoPalette.muted)
            }
            .padding(.top, 12)
            .modifier(StaggeredEditorialEntrance(index: 4, reduceMotion: reduceMotion))

        case .voiceDone:
            editorialLine("听到了。", size: headlineSize, index: 0)
            editorialLine("已记住你的声音。", size: headlineSize, index: 1)
            editorialMeta("声纹样本已在你的 Mac 本地学好", index: 2)

        case .device:
            EmptyView()
        }
    }

    private func inlineMoMoMark(size: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                .fill(MoMoPalette.ink)
            Image("MoMoStill")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .foregroundStyle(MoMoPalette.canvas)
                .padding(size * 0.08)
                .offset(y: size * 0.04)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    // MARK: - Act 4 · Device Selection (Apple Watch & iPhone ONLY)

    private func deviceSelectionLayer(compact: Bool) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                Text("平时用哪个设备\n随手记录？")
                    .font(.system(size: compact ? 27 : 30, weight: .semibold))
                    .tracking(-(compact ? 27 : 30) * 0.022)
                    .lineSpacing(4)
                    .foregroundStyle(MoMoPalette.ink)
                    .accessibilityAddTraits(.isHeader)

                Text("优先推荐 Apple Watch，之后随时可在设置切换。")
                    .font(.system(size: 14))
                    .foregroundStyle(MoMoPalette.muted)
                    .lineSpacing(3)
                    .padding(.top, compact ? 8 : 12)
                    .padding(.bottom, compact ? 22 : 30)

                VStack(spacing: 14) {
                    deviceRow(
                        device: .watch,
                        title: String(localized: "Apple Watch"),
                        symbol: "applewatch",
                        tag: String(localized: "推荐"),
                        subtitle: String(localized: "贴腕外露，收音清晰稳定"),
                        note: String(localized: "抬手即录、全天无感 · 需戴手表"),
                        caution: false,
                        index: 0
                    )
                    deviceRow(
                        device: .phone,
                        title: String(localized: "iPhone"),
                        symbol: "iphone",
                        tag: nil,
                        subtitle: String(localized: "无需手表，放桌上或配耳机可用"),
                        note: String(localized: "揣兜里收音差很多，容易发闷"),
                        caution: true,
                        index: 1
                    )
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, compact ? 22 : 38)
            .padding(.bottom, 100)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func deviceRow(
        device: CaptureDevice,
        title: String,
        symbol: String,
        tag: String?,
        subtitle: String,
        note: String,
        caution: Bool,
        index: Int
    ) -> some View {
        let selected = selectedDevice == device
        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(reduceMotion ? nil : .timingCurve(0.22, 1, 0.36, 1, duration: 0.25)) {
                selectedDevice = device
            }
        } label: {
            HStack(alignment: .top, spacing: 15) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(selected ? MoMoPalette.ink : MoMoPalette.paper)
                        .overlay {
                            if !selected {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(MoMoPalette.line, lineWidth: 0.5)
                            }
                        }
                    Image(systemName: symbol)
                        .font(.system(size: 20, weight: .regular))
                        .foregroundStyle(selected ? MoMoPalette.canvas : MoMoPalette.ink)
                }
                .frame(width: 44, height: 44)
                .padding(.top, 1)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(title)
                            .font(.system(size: 16.5, weight: .semibold))
                            .foregroundStyle(MoMoPalette.ink)
                        if let tag {
                            Text(tag)
                                .font(.system(size: 11, weight: .medium))
                                .padding(.horizontal, 7.5)
                                .padding(.vertical, 2)
                                .foregroundStyle(selected ? MoMoPalette.canvas : MoMoPalette.ink)
                                .background(
                                    selected ? MoMoPalette.ink : MoMoPalette.ink.opacity(0.08),
                                    in: Capsule()
                                )
                        }
                    }

                    Text(subtitle)
                        .font(.system(size: 13.5))
                        .foregroundStyle(MoMoPalette.ink.opacity(0.82))
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 6) {
                        if caution {
                            Circle()
                                .fill(MoMoPalette.amberDot)
                                .frame(width: 5, height: 5)
                        }
                        Text(note)
                            .font(.system(size: 12.5))
                            .foregroundStyle(caution ? MoMoPalette.amberText : MoMoPalette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                ZStack {
                    Circle()
                        .fill(selected ? MoMoPalette.ink : Color.clear)
                        .overlay {
                            if !selected {
                                Circle().strokeBorder(MoMoPalette.borderStrong, lineWidth: 1.5)
                            }
                        }
                    if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(MoMoPalette.canvas)
                    }
                }
                .frame(width: 22, height: 22)
                .padding(.top, 2)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 19)
            .background(
                selected ? MoMoPalette.paper : MoMoPalette.surface.opacity(0.82),
                in: RoundedRectangle(cornerRadius: 22, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(selected ? MoMoPalette.ink : MoMoPalette.line, lineWidth: selected ? 1.5 : 0.5)
            }
            .shadow(color: selected ? .black.opacity(0.08) : .clear, radius: 14, x: 0, y: 6)
            .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(MoMoPressableButtonStyle(scale: 0.985))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("onboarding.device.\(device.rawValue)")
        .modifier(StaggeredEditorialEntrance(index: index, reduceMotion: reduceMotion))
    }

    // MARK: - Single Bottom Primary Pill CTA

    private func bottomCTALayer(stage: OnboardingVisualStage) -> some View {
        VStack {
            Spacer()
            VStack(spacing: 10) {
                ctaButton(for: stage)

                if stage == .welcome {
                    Button {
                        showingTerms = true
                    } label: {
                        Text("继续即表示同意《隐私政策》与《使用条款》")
                            .font(.system(size: 11))
                            .foregroundStyle(MoMoPalette.muted.opacity(0.78))
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("welcome.terms")
                } else if stage == .connectLogging {
                    Button("取消") { login.cancel() }
                        .buttonStyle(.plain)
                        .font(.system(size: 13))
                        .foregroundStyle(MoMoPalette.muted)
                        .frame(minHeight: 34)
                }
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 16)
        }
    }

    private enum CTATone { case primary, waiting, listening }
    private enum CTAIcon { case tailscale, system(String) }

    private struct CTAConfig {
        let title: String
        var tone: CTATone = .primary
        var disabled = false
        var showSpinner = false
        var icon: CTAIcon? = nil
        var progress: Double = 0
        let accessibilityID: String
        var action: () -> Void = {}
    }

    private func ctaConfig(for stage: OnboardingVisualStage) -> CTAConfig {
        switch stage {
        case .welcome:
            return CTAConfig(title: String(localized: "开始连接 Mac"), accessibilityID: "welcome.start") {
                if mode == .preview { previewStage = .connectLogin }
                else { agent.advanceSetup(.connect) }
            }

        case .connectLogin:
            return CTAConfig(title: String(localized: "登录 Tailscale"), icon: .tailscale, accessibilityID: "onboarding.loginTailscale") {
                if mode == .preview { previewStage = .connectScan }
                else { login.begin(agent.tailnet) }
            }

        case .connectLogging:
            return CTAConfig(title: String(localized: "正在连接 Tailscale…"), tone: .waiting, disabled: true, showSpinner: true, accessibilityID: "onboarding.loginTailscale")

        case .connectScan:
            return CTAConfig(title: String(localized: "扫描配对码"), icon: .system("qrcode.viewfinder"), accessibilityID: "remote.scanMac") {
                if mode == .preview { previewStage = .connectCode }
                else { scanning = true }
            }

        case .connectContact:
            let hasFailure = visiblePairingFailure != nil
            return CTAConfig(
                title: hasFailure ? String(localized: "重试连接") : String(localized: "正在联系 Mac…"),
                tone: hasFailure ? .primary : .waiting,
                disabled: !hasFailure,
                showSpinner: !hasFailure,
                accessibilityID: "remote.retryPairing",
                action: { pairingRetryToken &+= 1 }
            )

        case .connectCode:
            if mode == .preview {
                return CTAConfig(title: String(localized: "模拟 Mac 已允许"), accessibilityID: "remote.retryPairing") {
                    previewStage = .connectReady
                }
            }
            if receiptEnded {
                return CTAConfig(title: String(localized: "重新扫码"), icon: .system("qrcode.viewfinder"), accessibilityID: "remote.scanMac") {
                    clearPairing()
                    scanning = true
                }
            }
            let hasFailure = visiblePairingFailure != nil
            return CTAConfig(
                title: hasFailure ? String(localized: "重试连接") : String(localized: "等待 Mac 允许…"),
                tone: hasFailure ? .primary : .waiting,
                disabled: !hasFailure,
                showSpinner: !hasFailure,
                accessibilityID: "remote.retryPairing",
                action: { pairingRetryToken &+= 1 }
            )

        case .connectVerify:
            return CTAConfig(title: String(localized: "正在验证连接…"), tone: .waiting, disabled: true, showSpinner: true, accessibilityID: "remote.retryPairing")

        case .connectReady:
            return CTAConfig(
                title: mode == .reconnect ? String(localized: "完成") : String(localized: "下一步"),
                accessibilityID: mode == .reconnect ? "onboarding.finish" : "onboarding.connectNext"
            ) {
                if mode == .preview { previewStage = .voiceReady }
                else if mode == .reconnect { finish() }
                else { agent.advanceSetup(agent.backendDataClient != nil ? .voice : .device) }
            }

        case .voiceReady:
            if voicePermissionDenied {
                return CTAConfig(title: String(localized: "前往系统设置"), accessibilityID: "voiceprint.onboarding.record") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }
            return CTAConfig(
                title: voiceError != nil ? String(localized: "再说一次") : String(localized: "开始说话"),
                disabled: voiceStarting,
                showSpinner: voiceStarting,
                accessibilityID: "voiceprint.onboarding.record"
            ) {
                if mode == .preview {
                    previewStage = .voiceDone
                } else {
                    voiceStartTask?.cancel()
                    voiceStartTask = Task { await startVoiceRecording() }
                }
            }

        case .voiceListen:
            let canFinishEarly = voiceElapsed >= 2.2
            return CTAConfig(
                title: canFinishEarly ? String(localized: "说完了，记住我的声音") : String(localized: "正在听清你的声音…"),
                tone: .listening,
                disabled: !canFinishEarly,
                progress: max(0.12, voiceProgress),
                accessibilityID: "voiceprint.onboarding.stop",
                action: triggerStopAndEnrollVoice
            )

        case .voiceUploading:
            return CTAConfig(
                title: String(localized: "正在学习你的声纹…"),
                tone: .waiting,
                disabled: true,
                showSpinner: true,
                progress: 1.0,
                accessibilityID: "voiceprint.onboarding.stop"
            )

        case .voiceDone:
            return CTAConfig(title: String(localized: "下一步"), accessibilityID: "voiceprint.onboarding.done") {
                if mode == .preview { previewStage = .device }
                else { agent.advanceSetup(.device) }
            }

        case .device:
            return CTAConfig(
                title: mode == .preview ? String(localized: "返回设置") : String(localized: "进入 MoMo"),
                accessibilityID: "onboarding.finish",
                action: completeDeviceStep
            )
        }
    }

    private func ctaButton(for stage: OnboardingVisualStage) -> some View {
        let cfg = ctaConfig(for: stage)
        let isPrimary = cfg.tone == .primary

        return Button(action: cfg.action) {
            ZStack {
                if cfg.tone == .listening {
                    GeometryReader { geo in
                        LinearGradient(
                            colors: [MoMoPalette.ink.opacity(0.11), MoMoPalette.ink.opacity(0.03)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: max(0, geo.size.width * min(1, max(0, cfg.progress))))
                        .animation(reduceMotion ? nil : .timingCurve(0.22, 1, 0.36, 1, duration: 0.32), value: cfg.progress)
                    }
                }

                HStack(spacing: 10) {
                    if cfg.showSpinner {
                        ProgressView()
                            .controlSize(.small)
                            .tint(isPrimary ? MoMoPalette.canvas : MoMoPalette.ink.opacity(0.74))
                            .accessibilityHidden(true)
                    } else if let icon = cfg.icon {
                        switch icon {
                        case .tailscale:
                            Image("TailscaleMark")
                                .resizable()
                                .frame(width: 20, height: 20)
                                .accessibilityHidden(true)
                        case .system(let symbol):
                            Image(systemName: symbol)
                                .font(.system(size: 17, weight: .medium))
                                .accessibilityHidden(true)
                        }
                    }
                    Text(cfg.title)
                        .font(.system(size: 16.5, weight: .medium))
                        .tracking(-0.16)
                }
                .foregroundStyle(isPrimary ? MoMoPalette.canvas : MoMoPalette.ink.opacity(0.76))
                .padding(.horizontal, 20)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .background(isPrimary ? MoMoPalette.ink : MoMoPalette.surface, in: Capsule())
            .clipShape(Capsule())
            .overlay {
                if !isPrimary {
                    Capsule().strokeBorder(MoMoPalette.line, lineWidth: 0.5)
                }
            }
            .shadow(color: isPrimary ? .black.opacity(0.18) : .clear, radius: 14, x: 0, y: 6)
        }
        .buttonStyle(MoMoPressableButtonStyle(scale: 0.978))
        .disabled(cfg.disabled)
        .accessibilityIdentifier(cfg.accessibilityID)
    }

    // MARK: - Connection Options Sheet (`⋯`)

    private var connectionOptionsSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(spacing: 10) {
                        connOptionRow(title: String(localized: "Tailscale 私有网络"), detail: String(localized: "推荐 · 直连"), id: "onboarding.tailscale") {
                            showingConnMenu = false
                            if mode == .preview {
                                previewStage = .connectScan
                            } else {
                                networkPrepared = false
                                if agent.tailnet.state != "Running" { login.begin(agent.tailnet) }
                            }
                        }
                        connOptionRow(title: String(localized: "加密中继"), detail: String(localized: "端到端加密"), id: "onboarding.relay") {
                            showingConnMenu = false
                            if mode == .preview { previewStage = .connectScan }
                            else { login.cancel(); networkPrepared = true }
                        }
                        connOptionRow(title: String(localized: "自建服务器"), detail: String(localized: "HTTPS 直连"), id: "onboarding.otherNetwork") {
                            showingConnMenu = false
                            if mode == .preview { previewStage = .connectScan }
                            else { login.cancel(); networkPrepared = true }
                        }
                        if mode != .preview, agent.pairing.pending != nil {
                            connOptionRow(title: String(localized: "重新扫描配对码"), detail: String(localized: "放弃当前待核对码"), id: "onboarding.rescan") {
                                showingConnMenu = false
                                clearPairing()
                                scanning = true
                            }
                        }
                        if mode != .preview, agent.tailnet.state == "Running" {
                            connOptionRow(title: String(localized: "退出 Tailscale 账号"), detail: String(localized: "切换其他账号"), id: "onboarding.logoutTailscale") {
                                showingConnMenu = false
                                Task {
                                    do {
                                        try await agent.tailnet.logout()
                                        networkPrepared = false
                                    } catch {
                                        login.error = error.localizedDescription
                                    }
                                }
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("连接帮助")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(MoMoPalette.muted)
                            .padding(.top, 4)
                        Text("1. 手机与 Mac 均打开 MoMo Agent，登录同一网络方式。")
                        Text("2. 在 Mac 打开 设置 › 手机，显示配对二维码。")
                        Text("3. 扫码并核对两端 6 位数字后，在 Mac 点击允许即可完成。")
                    }
                    .font(.system(size: 14))
                    .foregroundStyle(MoMoPalette.muted)
                    .lineSpacing(4)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .phonePageSurface()
            .navigationTitle("连接方式")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showingConnMenu = false }
                }
            }
        }
    }

    private func connOptionRow(
        title: String,
        detail: String,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(.system(size: 15))
                    .foregroundStyle(MoMoPalette.ink)
                Spacer()
                Text(detail)
                    .font(.system(size: 12.5))
                    .foregroundStyle(MoMoPalette.muted)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 15)
            .background(MoMoPalette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(MoMoPressableButtonStyle(scale: 0.985))
        .accessibilityIdentifier(id)
    }

    // MARK: - Stage Choreography Triggers

    private func triggerGesture(_ gesture: PersonalAgentGesture) {
        activeGesture = gesture
        gestureToken &+= 1
    }

    private func handleStageEntered(_ stage: OnboardingVisualStage, isInitial: Bool) {
        copyEpoch &+= 1
        stageGestureTask?.cancel()
        stageGestureTask = nil

        switch stage {
        case .welcome:
            stageGestureTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(isInitial ? 420 : 120))
                guard !Task.isCancelled, !isDismissed, currentStage == .welcome else { return }
                triggerGesture(.welcomeWave)
            }
        case .connectLogin:
            triggerGesture(.curiousPeek)
        case .connectScan, .voiceReady:
            triggerGesture(.eagerPerk)
        case .connectReady:
            rippleUsesLiveColor = true
            rippleToken &+= 1
            triggerGesture(.celebratePop)
        case .voiceDone:
            rippleUsesLiveColor = false
            rippleToken &+= 1
            triggerGesture(.warmSmile)
            stageGestureTask = Task { @MainActor in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(3600))
                    guard !Task.isCancelled, !isDismissed, currentStage == .voiceDone else { return }
                    if scenePhase == .active && !reduceMotion && isStageVisualActive {
                        triggerGesture(.warmSmile)
                    }
                }
            }
        default:
            break
        }
    }

    // MARK: - Actions & Real Business Logic

    private func clearPairing() {
        do { try agent.pairing.clear() } catch { agent.pairing.failure = error.localizedDescription }
    }

    private func skipVoiceStep() {
        handleVoiceInterruption(message: nil)
        if mode == .preview {
            previewStage = .device
        } else {
            agent.advanceSetup(.device)
        }
    }

    private func completeDeviceStep() {
        if mode == .preview {
            finish()
            return
        }
        if let settings = earphone?.settings {
            settings.select(selectedDevice)
            if selectedDevice == .phone {
                // Keep iPhone capture ready without silently starting live recording during onboarding;
                // tapping the Home iPhone badge starts capture cleanly on user intent.
                settings.setEarphoneStoppedByUser(true)
            }
        }
        PhoneOnboardingState.setHomeBadgeGuidePending(true)
        finish()
    }

    // MARK: - Real Voiceprint Recording & Mac Enrollment

    private func acquireLeaseIfNeeded() async -> Bool {
        if audioLeaseID != nil { return !isDismissed && !Task.isCancelled }
        guard let earphone else { return !isDismissed && !Task.isCancelled }
        let acquired = await earphone.acquireAudioSessionLease()
        if isDismissed || Task.isCancelled {
            earphone.releaseAudioSessionLease(acquired)
            return false
        }
        audioLeaseID = acquired
        return true
    }

    private func releaseLeaseIfNeeded() {
        guard let leaseID = audioLeaseID else { return }
        audioLeaseID = nil
        earphone?.releaseAudioSessionLease(leaseID)
    }

    private func startVoiceRecording() async {
        guard !voiceStarting, !voiceRecording, !voiceUploading, !isDismissed else { return }
        voiceStarting = true
        voiceError = nil
        voicePermissionDenied = false
        defer {
            voiceStarting = false
            voiceStartTask = nil
        }

        let granted = await AVAudioApplication.requestRecordPermission()
        guard !isDismissed, !Task.isCancelled else { return }
        guard granted else {
            voicePermissionDenied = true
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
            guard let started = try VoiceprintRecordingSession.startRecorder(prefix: "momo-onboarding-voice") else {
                await VoiceprintRecordingSession.deactivate()
                releaseLeaseIfNeeded()
                voiceError = String(localized: "无法启动录音，请重试。")
                return
            }
            recorder = started.recorder
            recordingURL = started.url
            voiceElapsed = 0
            voiceEnergy = 0
            voiceProgress = 0.12
            voiceRecording = true
            meterTask?.cancel()
            meterTask = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(80))
                    guard !Task.isCancelled, let r = recorder else { return }
                    guard r.isRecording else {
                        if voiceRecording {
                            handleVoiceInterruption(message: String(localized: "录音已中断，请重试。"))
                        }
                        return
                    }
                    r.updateMeters()
                    let power = Double(r.averagePower(forChannel: 0))
                    let normalized = max(0.0, min(1.0, (power + 50.0) / 42.0))
                    voiceEnergy = normalized
                    voiceElapsed = r.currentTime
                    if normalized > 0.14 {
                        voiceProgress = min(1.0, voiceProgress + (0.014 + normalized * 0.026))
                    }
                    if normalized > 0.62 {
                        let uptime = ProcessInfo.processInfo.systemUptime
                        if uptime - lastSparkleUptime > 1.2 {
                            lastSparkleUptime = uptime
                            voiceSparkleActive = true
                            sparkleResetTask?.cancel()
                            sparkleResetTask = Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(420))
                                if !Task.isCancelled { voiceSparkleActive = false }
                            }
                        }
                    }
                    if (voiceProgress >= 1.0 && voiceElapsed >= 3.2) || voiceElapsed >= 25.0 {
                        triggerStopAndEnrollVoice()
                        return
                    }
                }
            }
        } catch {
            await VoiceprintRecordingSession.deactivate()
            releaseLeaseIfNeeded()
            voiceError = error.localizedDescription
        }
    }

    private func triggerStopAndEnrollVoice() {
        guard voiceEnrollTask == nil, !voiceUploading, recorder != nil || recordingURL != nil else { return }
        voiceEnrollTask = Task { await stopAndEnrollVoice() }
    }

    private func stopAndEnrollVoice() async {
        defer { voiceEnrollTask = nil }
        meterTask?.cancel()
        meterTask = nil
        sparkleResetTask?.cancel()
        voiceSparkleActive = false
        recorder?.stop()
        recorder = nil
        voiceRecording = false
        voiceEnergy = 0
        let url = recordingURL
        recordingURL = nil
        let leaseToRelease = audioLeaseID
        audioLeaseID = nil
        await VoiceprintRecordingSession.deactivate()
        if let leaseToRelease { earphone?.releaseAudioSessionLease(leaseToRelease) }

        guard let url else { return }
        defer { try? FileManager.default.removeItem(at: url) }
        guard !isDismissed, !Task.isCancelled else { return }

        guard let client = agent.backendDataClient else {
            voiceError = String(localized: "未连接到 Mac。")
            return
        }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            voiceError = String(localized: "未录到声音，请重试。")
            return
        }

        voiceUploading = true
        voiceError = nil
        defer { voiceUploading = false }
        do {
            let enrolled = try await VoiceprintRecordingSession.enrollSample(data: data, client: client)
            guard !isDismissed, !Task.isCancelled else { return }
            agent.upsertCachedVoiceprintProfile(enrolled.profile)
            voiceDone = true
        } catch is CancellationError {
            return
        } catch {
            if !isDismissed { voiceError = error.localizedDescription }
        }
    }

    private func handleVoiceInterruption(message: String?) {
        voiceStartTask?.cancel()
        voiceStartTask = nil
        voiceEnrollTask?.cancel()
        voiceEnrollTask = nil
        let wasRecording = recorder != nil
        meterTask?.cancel()
        meterTask = nil
        sparkleResetTask?.cancel()
        voiceSparkleActive = false
        recorder?.stop()
        recorder = nil
        voiceRecording = false
        voiceEnergy = 0
        if let url = recordingURL {
            try? FileManager.default.removeItem(at: url)
            recordingURL = nil
        }
        if let message { voiceError = message }
        guard !voiceStarting else { return }
        let leaseToRelease = audioLeaseID
        audioLeaseID = nil
        if wasRecording {
            Task { @MainActor in
                await VoiceprintRecordingSession.deactivate()
                if let leaseToRelease { earphone?.releaseAudioSessionLease(leaseToRelease) }
            }
        } else if let leaseToRelease {
            earphone?.releaseAudioSessionLease(leaseToRelease)
        }
    }

    // MARK: - Pure Testable Helpers

    static func isConnectedForFlow(
        mode: Mode,
        hasStore: Bool,
        hasPendingPairing: Bool,
        completionGeneration: Int,
        initialGeneration: Int?
    ) -> Bool {
        guard hasStore, !hasPendingPairing else { return false }
        if mode == .reconnect {
            return completionGeneration > (initialGeneration ?? completionGeneration)
        }
        return true
    }

    static func resolveConnectStage(
        isConnectedForFlow: Bool,
        hasPendingPairing: Bool,
        receiptState: String?,
        hasPairingFailure: Bool,
        isLoginBusy: Bool,
        canScan: Bool
    ) -> OnboardingVisualStage {
        if isConnectedForFlow { return .connectReady }
        if hasPendingPairing {
            if let receiptState {
                if receiptState == "approved" && !hasPairingFailure { return .connectVerify }
                return .connectCode
            }
            return .connectContact
        }
        if isLoginBusy { return .connectLogging }
        return canScan ? .connectScan : .connectLogin
    }

    static func formattedPairingCode(_ raw: String) -> String {
        let digits = raw.filter { !$0.isWhitespace }
        guard digits.count == 6 else { return raw }
        let idx = digits.index(digits.startIndex, offsetBy: 3)
        return "\(digits[..<idx]) \(digits[idx...])"
    }
}

// MARK: - Editorial Micro-Components

private struct StaggeredEditorialEntrance: ViewModifier {
    let index: Int
    let reduceMotion: Bool
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .opacity(shown || reduceMotion ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : 12)
            .blur(radius: shown || reduceMotion ? 0 : 5)
            .onAppear {
                guard !reduceMotion else { shown = true; return }
                withAnimation(.timingCurve(0.22, 1, 0.36, 1, duration: 0.72).delay(Double(index) * 0.095 + 0.05)) {
                    shown = true
                }
            }
    }
}

private struct LiveVoiceEqualizerGlyph: View {
    let energy: Double
    private let weights: [Double] = [0.48, 1.0, 0.76, 0.42]

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<weights.count, id: \.self) { idx in
                Capsule()
                    .fill(MoMoPalette.ink)
                    .scaleEffect(y: CGFloat(0.24 + energy * weights[idx]), anchor: .center)
                    .animation(.linear(duration: 0.08), value: energy)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct PulsingListenDot: View {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dimmed = false

    var body: some View {
        Circle()
            .fill(MoMoPalette.failure)
            .frame(width: 6, height: 6)
            .opacity(active && !reduceMotion && dimmed ? 0.30 : 1.0)
            .accessibilityHidden(true)
            .onAppear {
                guard active && !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.75).repeatForever(autoreverses: true)) {
                    dimmed = true
                }
            }
    }
}

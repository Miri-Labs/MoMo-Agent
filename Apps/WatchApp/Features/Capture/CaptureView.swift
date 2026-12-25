import SwiftUI
import WatchKit
import MoMoContracts
import MoMoRecording

enum WatchRightButtonRole: String, Sendable {
    case mute
    case details

    var displayName: String {
        switch self {
        case .mute: String(localized: "静音暂歇")
        case .details: String(localized: "录音信息")
        }
    }

    var next: WatchRightButtonRole { self == .mute ? .details : .mute }
}

struct CaptureView: View {
    let runtime: WatchRuntime
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @AppStorage("momo.watch.faceModeEnabled") private var faceModeEnabled = false
    @AppStorage("momo.watch.faceStyle") private var faceStyleRaw = WatchFaceStyle.companion.rawValue
    @AppStorage("momo.watch.rightButtonRole") private var rightButtonRoleRaw = WatchRightButtonRole.mute.rawValue
    @ScaledMetric(relativeTo: .caption2) private var scaledMicroCaptionSize: CGFloat = 10
    @State private var presentedSheet: CaptureSheet?
    @State private var faceControlsVisible = false
    @State private var faceControlsRevealToken: UInt64 = 0
    @State private var diagnosticSessionID: UUID?
    @State private var busy = false
    @State private var actionFailure: String?
    @State private var tapReaction: MoMoReactionEvent?
    @State private var tapReactionSeq: UInt64 = 0
    @State private var showSyncSettledCaption = false
    @State private var syncSettledToken: UInt64 = 0

    private var watchFaceStyle: WatchFaceStyle {
        WatchFaceStyle(rawValue: faceStyleRaw) ?? .companion
    }

    private var rightButtonRole: WatchRightButtonRole {
        WatchRightButtonRole(rawValue: rightButtonRoleRaw) ?? .mute
    }

    /// Cover active recording (including brief interruptions/calls) while never masking an explicit pause.
    private var showingWatchFace: Bool {
        faceModeEnabled && hasActiveSession && !isPaused
    }

    var body: some View {
        NavigationStack {
            Group {
                if showingWatchFace {
                    WatchFaceView(style: watchFaceStyle)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture {
                            guard !isLuminanceReduced else { return }
                            withAnimation(.easeOut(duration: 0.18)) {
                                faceControlsVisible.toggle()
                            }
                            if faceControlsVisible {
                                faceControlsRevealToken &+= 1
                            }
                        }
                        .accessibilityAction(named: "更多") {
                            presentedSheet = .more
                        }
                        .task(id: faceControlsRevealToken) {
                            guard faceControlsVisible else { return }
                            try? await Task.sleep(for: .seconds(3.5))
                            guard !Task.isCancelled else { return }
                            withAnimation(.easeOut(duration: 0.3)) {
                                faceControlsVisible = false
                            }
                        }
                        .onChange(of: isLuminanceReduced) { _, reduced in
                            if reduced { faceControlsVisible = false }
                        }
                } else {
                    GeometryReader { geometry in
                        captureContent(size: geometry.size)
                            .frame(width: geometry.size.width, height: geometry.size.height)
                    }
                    .ignoresSafeArea()
                }
            }
            .toolbar(showingWatchFace && (!faceControlsVisible || isLuminanceReduced) ? .hidden : .visible, for: .navigationBar)
            .toolbar {
                // Reserve the leading slot in standard capture view so watchOS centers its system clock.
                if !showingWatchFace {
                    ToolbarItem(placement: .topBarLeading) {
                        Color.clear
                            .frame(width: 1, height: 1)
                            .accessibilityHidden(true)
                            .allowsHitTesting(false)
                    }
                }
                if !isLuminanceReduced && (!showingWatchFace || faceControlsVisible) {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { presentedSheet = .more } label: {
                            Image(systemName: "ellipsis")
                                .overlay(alignment: .topTrailing) {
                                    if showsMoreBadge && !showingWatchFace {
                                        Circle()
                                            .fill(MoMoPeekColors.amber)
                                            .frame(width: 6, height: 6)
                                            .offset(x: 4, y: -4)
                                            .accessibilityHidden(true)
                                    }
                                }
                        }
                        .tint(MoMoPalette.surface)
                        .foregroundStyle(MoMoPalette.ink)
                        .accessibilityLabel("更多")
                        .accessibilityIdentifier("capture.more")
                    }
                }
            }
            .onAppear {
                runtime.captureMeter.setPresented(presentedSheet == nil && !showingWatchFace)
            }
            .onChange(of: presentedSheet) {
                runtime.captureMeter.setPresented(presentedSheet == nil && !showingWatchFace)
            }
            .onChange(of: showingWatchFace) { _, showing in
                if showing { tapReaction = nil }
                runtime.captureMeter.setPresented(presentedSheet == nil && !showing)
            }
            .onChange(of: isRecording) { _, recording in
                if !recording { showSyncSettledCaption = false }
            }
            .onChange(of: runtime.pendingChunkCount) { oldCount, newCount in
                if oldCount > 0 && newCount == 0 && isRecording && !isLuminanceReduced
                    && !showingWatchFace && presentedSheet == nil && scenePhase == .active {
                    triggerReaction(.settled, haptic: .success)
                    showSyncSettledCaption = true
                    syncSettledToken &+= 1
                }
            }
            .task(id: syncSettledToken) {
                guard showSyncSettledCaption else { return }
                try? await Task.sleep(for: .milliseconds(1_600))
                guard !Task.isCancelled else { return }
                showSyncSettledCaption = false
            }
            .sheet(item: $presentedSheet) { sheet in
                switch sheet {
                case .details: details
                case .more: more
                case .diagnostics:
                    if let diagnosticSessionID {
                        CaptureDiagnosticHistoryView(sessionID: diagnosticSessionID, label: diagnosticLabel) {
                            try await runtime.captureDiagnosticHistory(sessionID: diagnosticSessionID)
                        }
                    }
                }
            }
            .alert("操作未完成", isPresented: Binding(get: { actionFailure != nil }, set: { if !$0 { actionFailure = nil } })) {
                Button("知道了", role: .cancel) { actionFailure = nil }
            } message: { Text(actionFailure ?? "") }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                await runtime.bootstrap()
                #if DEBUG && targetEnvironment(simulator)
                // README screenshots: start the simulator test capture without a tap.
                if ProcessInfo.processInfo.environment["MOMO_WATCH_TEST_AUTOSTART"] == "1",
                   ProcessInfo.processInfo.environment["MOMO_WATCH_TEST_RUN_ID"] != nil,
                   runtime.captureReady, !hasActiveSession {
                    try? await runtime.start()
                    runtime.captureMeter.seedShowcaseWaveform()
                }
                #endif
            }
            .containerBackground(Color.black, for: .navigation)
        }
        .foregroundStyle(MoMoPalette.ink)
        .tint(MoMoPalette.ink)
    }

    private var isRecording: Bool { runtime.captureActivity == .recording }
    private var canStopRecording: Bool { runtime.sessionID != nil && runtime.captureIntent != .stopped }
    private var showsCapacityStop: Bool {
        runtime.sessionID != nil && runtime.captureIntent == .paused &&
        (runtime.diagnostic?.code == .lowSpace || runtime.diagnostic?.code == .capacityUnavailable)
    }
    private var isPaused: Bool {
        runtime.sessionID != nil && runtime.captureIntent == .paused &&
        !showsCapacityStop && runtime.captureActivity != .failed
    }
    private var hasActiveSession: Bool {
        (runtime.sessionID != nil && runtime.captureIntent != .stopped) ||
        showsCapacityStop || isRecording || runtime.captureActivity == .starting || runtime.isFinalizingCapture
    }
    private var showsRecoveryControl: Bool {
        hasActiveSession && !isRecording && !isPaused && runtime.captureActivity != .starting && !runtime.isFinalizingCapture
    }
    private var isActivelySyncing: Bool {
        isRecording && runtime.pendingChunkCount > 0 &&
        (runtime.synchronizationState == .transferring || runtime.synchronizationState == .awaitingConfirmation)
    }
    private var isVoiceActive: Bool {
        isRecording && runtime.captureMeter.isVoiceActive
    }
    private var showsMoreBadge: Bool {
        isActivelySyncing || showsRecoveryControl ||
        runtime.failure != nil || runtime.syncFailure != nil || runtime.archiveFailure != nil ||
        runtime.pendingReceiver != nil
    }
    private var peekMode: MoMoPeekMode {
        if isLuminanceReduced { return .aod }
        if !hasActiveSession || runtime.captureIntent == .stopped { return .idle }
        if showsRecoveryControl { return .interrupted }
        if isPaused { return .muted }
        if isActivelySyncing { return .syncing }
        return .listening
    }

    private var recoveryPresentation: (title: String, icon: String, hint: String) {
        if showsCapacityStop {
            return (String(localized: "重试录音"), "arrow.clockwise", String(localized: "空间恢复后重新尝试录音，已录下的内容会保留"))
        }
        switch runtime.captureActivity {
        case .failed:
            return (String(localized: "重试录音"), "arrow.clockwise", String(localized: "重新尝试声音采集，已录下的内容会保留"))
        case .idle, .starting, .recording, .interrupted, .stopped:
            return (String(localized: "继续录音"), "mic", String(localized: "恢复被中断的声音采集，已录下的内容会保留"))
        }
    }

    private var microCaption: String {
        if !runtime.captureReady {
            return runtime.failure == nil ? String(localized: "正在准备录音") : String(localized: "录音资料未能打开")
        }
        if runtime.isFinalizingCapture { return String(localized: "正在保存录音") }
        if showsCapacityStop {
            return runtime.diagnostic?.code == .lowSpace
                ? String(localized: "空间不足，已停止")
                : String(localized: "无法检查可用空间")
        }
        if showSyncSettledCaption && isRecording { return String(localized: "已同步到 iPhone") }
        if isPaused { return String(localized: "已静音暂歇") }
        if runtime.captureActivity == .starting { return String(localized: "正在启动") }
        if isRecording {
            if isActivelySyncing { return String(localized: "↑ 同步 \(runtime.pendingChunkCount) 段") }
            return isVoiceActive ? String(localized: "听见你在说") : String(localized: "一直在听")
        }
        if runtime.captureActivity == .interrupted { return String(localized: "录音暂时中断") }
        return String(localized: "录音已停止")
    }

    private var microCaptionColor: Color {
        if showSyncSettledCaption && isRecording { return MoMoPeekColors.settledGreen }
        if isActivelySyncing || showsRecoveryControl { return MoMoPeekColors.syncInk }
        return MoMoPeekColors.charcoal.opacity(isVoiceActive ? 0.72 : 0.48)
    }

    private var startTitle: String {
        if runtime.isFinalizingCapture { return String(localized: "正在保存录音…") }
        if busy { return String(localized: "正在启动…") }
        if !runtime.captureReady, runtime.failure != nil { return String(localized: "重试准备录音") }
        return String(localized: "轻触以开始")
    }

    private func captureContent(size: CGSize) -> some View {
        let cheekButtonSize = min(38, max(32, size.width * 0.175))
        let horizontalInset = max(10, size.width * 0.055)
        let bottomInset = max(10, size.height * 0.048)
        let captionSize = min(11.5, scaledMicroCaptionSize)
        let showsActiveChin = !isLuminanceReduced && hasActiveSession && !showsRecoveryControl
        let cheekSlotSize: CGFloat = 42
        let chinWaveform = showsActiveChin ? MoMoChinWaveform(
            caption: microCaption,
            captionColor: microCaptionColor,
            captionSize: captionSize,
            sideInset: horizontalInset + cheekSlotSize + 4,
            bottomInset: bottomInset,
            minHeight: cheekSlotSize
        ) : nil

        return ZStack(alignment: .bottom) {
            MoMoPeekStageView(
                mode: peekMode,
                meter: runtime.captureMeter,
                isRecording: isRecording,
                isPresented: presentedSheet == nil,
                reaction: tapReaction,
                chinWaveform: chinWaveform
            )
            .contentShape(Rectangle())
            .onTapGesture { handleTapMoMo() }

            if !isLuminanceReduced {
                if !hasActiveSession {
                    VStack(spacing: 4) {
                        if !runtime.captureReady && runtime.failure != nil {
                            MoMoCaptionText(text: microCaption, color: microCaptionColor, size: captionSize)
                        }
                        startPillControl
                    }
                    .padding(.horizontal, horizontalInset)
                    .padding(.bottom, bottomInset)
                } else if showsRecoveryControl {
                    VStack(spacing: 4) {
                        MoMoCaptionText(text: microCaption, color: microCaptionColor, size: captionSize)
                        recoveryPillControl
                    }
                    .padding(.horizontal, horizontalInset)
                    .padding(.bottom, bottomInset)
                } else {
                    activeCheekControls(buttonSize: cheekButtonSize)
                        .padding(.horizontal, horizontalInset)
                        .padding(.bottom, bottomInset)
                }
            }
        }
    }

    private var startPillControl: some View {
        Button { startRecordingFromTap() } label: {
            Text(startTitle)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MoMoPeekColors.cream)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .modifier(CapturePillStyle(fill: MoMoPeekColors.charcoal.opacity(0.84), stroke: MoMoPeekColors.charcoal.opacity(0.14)))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("capture.start")
        .accessibilityHint(runtime.captureReady ? String(localized: "开始或继续使用手表麦克风录音") : String(localized: "重新打开本机录音资料，成功后开始录音"))
        .disabled(busy || (!runtime.captureReady && runtime.isRecoveringArchive) || runtime.isFinalizingCapture)
    }

    private var recoveryPillControl: some View {
        Button { resumeRecordingFromTap() } label: {
            HStack(spacing: 5) {
                Image(systemName: recoveryPresentation.icon)
                    .font(.system(size: 12, weight: .semibold))
                Text(recoveryPresentation.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .foregroundStyle(Color(.sRGB, red: 246 / 255, green: 208 / 255, blue: 150 / 255))
            .modifier(CapturePillStyle(fill: MoMoPeekColors.charcoal, stroke: MoMoPeekColors.amber.opacity(0.6)))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("capture.primary")
        .accessibilityHint(recoveryPresentation.hint)
        .disabled(busy || !runtime.captureReady || runtime.captureActivity == .starting || runtime.isFinalizingCapture)
    }

    private func activeCheekControls(buttonSize: CGFloat) -> some View {
        HStack(alignment: .center) {
            CheekFrostedCircleButton(
                systemImage: "clock",
                size: buttonSize,
                style: isPaused ? .subdued : .frosted,
                accessibilityLabel: String(localized: "切换表盘模式")
            ) {
                WKInterfaceDevice.current().play(.click)
                faceModeEnabled = true
                revealFaceControls()
            }
            .accessibilityIdentifier("capture.watchFaceToggle")
            .disabled(busy || isPaused || runtime.captureActivity == .starting || runtime.isFinalizingCapture)

            Spacer(minLength: 0)

            if isPaused || rightButtonRole == .mute {
                CheekFrostedCircleButton(
                    systemImage: isPaused ? "mic.slash" : "mic",
                    size: buttonSize,
                    style: isPaused ? .coral : .frosted,
                    accessibilityLabel: isPaused ? String(localized: "恢复聆听") : String(localized: "静音暂歇")
                ) {
                    togglePauseMute()
                }
                .accessibilityIdentifier("capture.mute")
                .disabled(busy || !runtime.captureReady || runtime.captureActivity == .starting || runtime.isFinalizingCapture)
            } else {
                CheekFrostedCircleButton(
                    systemImage: "text.alignleft",
                    size: buttonSize,
                    style: .frosted,
                    accessibilityLabel: String(localized: "录音信息")
                ) {
                    WKInterfaceDevice.current().play(.click)
                    presentedSheet = .details
                }
                .accessibilityIdentifier("capture.detailsShortcut")
            }
        }
    }

    private func handleTapMoMo() {
        guard !isLuminanceReduced, !busy else { return }
        if !hasActiveSession {
            guard !(!runtime.captureReady && runtime.isRecoveringArchive), !runtime.isFinalizingCapture else { return }
            startRecordingFromTap()
        } else if showsRecoveryControl {
            guard runtime.captureReady, runtime.captureActivity != .starting, !runtime.isFinalizingCapture else { return }
            resumeRecordingFromTap()
        } else if isRecording {
            triggerReaction(.wink, haptic: .click)
        }
    }

    private func startRecordingFromTap() {
        triggerReaction(.wink, haptic: .start)
        perform {
            if !runtime.captureReady { await runtime.bootstrap() }
            guard runtime.captureReady else { return }
            try await runtime.start()
        }
    }

    private func resumeRecordingFromTap() {
        triggerReaction(.wink, haptic: .start)
        perform {
            try await runtime.resume()
        }
    }

    private func togglePauseMute() {
        if isPaused {
            resumeRecordingFromTap()
        } else if isRecording {
            WKInterfaceDevice.current().play(.click)
            perform {
                try await runtime.pause()
            }
        }
    }

    private func revealFaceControls() {
        faceControlsVisible = true
        faceControlsRevealToken &+= 1
    }

    private func triggerReaction(_ reaction: MoMoTapReaction, haptic: WKHapticType) {
        WKInterfaceDevice.current().play(haptic)
        tapReactionSeq &+= 1
        tapReaction = MoMoReactionEvent(kind: reaction, startedAt: ProcessInfo.processInfo.systemUptime, id: tapReactionSeq)
    }

    private var more: some View {
        NavigationStack {
            List {
                Section {
                    if runtime.failure != nil || runtime.syncFailure != nil || runtime.archiveFailure != nil {
                        Button("查看提示") { presentedSheet = .details }
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("capture.showFailure")
                    }
                    if hasActiveSession {
                        Button {
                            faceModeEnabled.toggle()
                            if faceModeEnabled { revealFaceControls() }
                            presentedSheet = nil
                        } label: {
                            HStack {
                                Label(
                                    faceModeEnabled ? String(localized: "切换普通模式") : String(localized: "切换表盘模式"),
                                    systemImage: faceModeEnabled ? "waveform" : "clock"
                                )
                                Spacer(minLength: 4)
                            }
                        }
                        .accessibilityIdentifier("capture.more.toggleFaceMode")
                        .disabled(isPaused)
                        if faceModeEnabled {
                            faceStyleRow
                        }
                        if canStopRecording {
                            stopRecordingButton(identifier: "capture.more.stop")
                        }
                    }
                    Button("录音信息") { presentedSheet = .details }
                        .accessibilityIdentifier("capture.info")
                    if isRecording || isPaused {
                        Button {
                            presentedSheet = nil
                            togglePauseMute()
                        } label: {
                            Label(
                                isPaused ? String(localized: "恢复聆听") : String(localized: "静音暂歇"),
                                systemImage: isPaused ? "mic" : "mic.slash"
                            )
                        }
                        .accessibilityIdentifier("capture.more.toggleMute")
                        .disabled(busy || runtime.isFinalizingCapture)
                    }
                    if !hasActiveSession {
                        Toggle(isOn: $faceModeEnabled) {
                            Label("表盘模式", systemImage: "clock")
                        }
                        .accessibilityIdentifier("capture.more.toggleFaceMode")
                        if faceModeEnabled {
                            faceStyleRow
                        }
                    }
                    if runtime.sessionID != nil || runtime.diagnostic != nil {
                        Button("采集诊断") {
                            guard let session = runtime.sessionID ?? runtime.diagnostic?.sessionID else { return }
                            diagnosticSessionID = session
                            presentedSheet = .diagnostics
                        }
                        .accessibilityIdentifier("capture.diagnostics")
                    }
                } footer: {
                    if showingWatchFace {
                        Text(String(localized: "表盘模式下轻点屏幕可唤出右上角菜单。"))
                    }
                }
                Section {
                    Toggle("地点上下文与自动续录", isOn: Binding(
                        get: { runtime.continuityEnabled },
                        set: { enabled in Task { await runtime.setContinuityEnabled(enabled) } }
                    ))
                    .tint(.green)
                    .accessibilityIdentifier("capture.continuityToggle")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if runtime.continuityEnabled && (runtime.continuityStatus == .awaitingPermission || runtime.continuityStatus == .unavailable) {
                            Text(continuityStatusLabel)
                                .foregroundStyle(.orange)
                                .accessibilityIdentifier("capture.more.continuityStatus")
                        }
                        Text("默认关闭。开启后以低功耗记录录音所在大致区域（同步至 iPhone「到访地点」与生活手账），并辅助通话、Siri 等中断后 1 小时内自动续录（电量 ≤10% 自动停用），不写入体能训练或健身圆环。建议在手表「设置 → 通用 → 返回表盘 → MoMo Agent」开启「返回 App」以提升续录稳定性。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("capture.returnToClockGuidance")
                    }
                }
                Section {
                    rightButtonRoleRow
                }
                Section {
                    Text("版本 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")")
                        .font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("capture.build")
                        .listRowBackground(Color.clear)
                }
            }
            .navigationTitle("更多")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { presentedSheet = nil }
                        .accessibilityIdentifier("capture.more.close")
                }
            }
            .containerBackground(MoMoPalette.canvas, for: .navigation)
        }
        .tint(MoMoPalette.surface)
        .foregroundStyle(MoMoPalette.ink)
    }

    private var faceStyleRow: some View {
        Button {
            faceStyleRaw = watchFaceStyle.next.rawValue
        } label: {
            HStack {
                Text("表盘样式")
                Spacer(minLength: 8)
                Text(watchFaceStyle.displayName)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("capture.more.faceStyle")
    }

    private var rightButtonRoleRow: some View {
        Button {
            rightButtonRoleRaw = rightButtonRole.next.rawValue
        } label: {
            HStack {
                Text("右下快捷钮")
                Spacer(minLength: 8)
                Text(rightButtonRole.displayName)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("capture.more.rightButtonRole")
    }

    private func stopRecordingButton(identifier: String) -> some View {
        Button("结束录音", role: .destructive) {
            perform {
                try await runtime.stop()
                presentedSheet = nil
            }
        }
        .foregroundStyle(.red)
        .accessibilityIdentifier(identifier)
        .disabled(busy || runtime.isFinalizingCapture)
    }

    private var details: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if runtime.captureReady && runtime.isRecoveringArchive {
                        Text("后台\(runtime.archiveState.description)，不影响当前录音。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if let failure = runtime.failure ?? runtime.archiveFailure ?? runtime.syncFailure {
                        Text(failure).font(.footnote).foregroundStyle(.orange)
                            .accessibilityIdentifier("capture.failure")
                        Button("关闭提示") { runtime.dismissFailure() }
                            .accessibilityIdentifier("capture.failure.dismiss")
                    }
                    if showsCapacityStop {
                        Text("已保存且未确认的录音会继续保留。连接 iPhone 完成接收或腾出空间后，点重试录音。")
                            .font(.footnote).foregroundStyle(.orange)
                            .accessibilityIdentifier("capture.capacityStop")
                    }
                    Text("本次录音").font(.headline)
                    Text(Duration.seconds(runtime.elapsedSeconds).formatted(.time(pattern: .hourMinuteSecond)))
                        .font(.system(.title2, design: .monospaced)).monospacedDigit()
                        .accessibilityLabel("本次录音时长")
                        .accessibilityValue(Duration.seconds(runtime.elapsedSeconds).formatted(.units(allowed: [.hours, .minutes, .seconds])))
                        .accessibilityIdentifier("capture.elapsed")
                    if isPaused {
                        Text("当前已暂停收音，原音已安全保留。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("capture.pausedSummary")
                    }
                    if runtime.captureActivity == .recording || runtime.captureActivity == .interrupted {
                        Text(continuityStatusLabel)
                            .font(.footnote)
                            .foregroundStyle(continuityStatusColor)
                            .accessibilityIdentifier("capture.continuity")
                    }
                    if canStopRecording {
                        stopRecordingButton(identifier: "capture.stop")
                    }
                    Text("自动同步到 iPhone").font(.headline)
                    Text(runtime.synchronizationState.description)
                        .accessibilityIdentifier("capture.syncState")
                    if runtime.captureActivity == .recording {
                        Text("手表正在本机录音，同步等待不影响录制。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Text("\(runtime.pendingChunkCount) 个片段等待接收确认")
                        .accessibilityIdentifier("capture.pendingChunks")
                    if runtime.queuedFileCount > 0 {
                        Text("其中 \(runtime.queuedFileCount) 个片段在系统传输队列中")
                            .font(.footnote)
                            .accessibilityIdentifier("capture.queuedChunks")
                    }
                    Text("待确认时长 \(Duration.seconds(runtime.pendingDuration).formatted(.time(pattern: .hourMinuteSecond)))")
                    Text("手表会保留原音，直到手机完成接收并确认。").font(.footnote).foregroundStyle(.secondary)
                    Text("待确认也可能包含已到手机、正在等待回执的片段，不影响继续录音。")
                        .font(.footnote).foregroundStyle(.secondary)
                    if let snapshot = runtime.phoneStatus, case .phone(let status) = snapshot.payload {
                        Text("手机上次报告：\(status.recordingCount) 次录音，\(status.pendingAnalysisCount) 项待处理").font(.footnote)
                        Text(snapshot.sampledAt, format: .dateTime.month().day().hour().minute().second()).font(.caption)
                    }
                    if let diagnostic = runtime.diagnostic {
                        Text("最近采集事件：\(diagnosticLabel(diagnostic.code))").font(.footnote)
                        Text(diagnostic.timestamp, format: .dateTime.hour().minute().second()).font(.caption)
                        if let capacity = diagnostic.capacity {
                            Text("可用 \(capacity.availableBytes.formatted(.byteCount(style: .file)))；本次需预留 \(capacity.budget.requiredBytes.formatted(.byteCount(style: .file)))")
                                .font(.footnote)
                        }
                    }
                    if runtime.pendingReceiver != nil {
                        Text("手机资料库发生变化。确认后，仍在手表上的片段会传到这个资料库。")
                        Text("已经从手表清理的原音不会自动恢复。").font(.footnote).foregroundStyle(.secondary)
                        Button("使用新的手机资料库") { perform { try await runtime.confirmReceiverChange() } }
                    } else if runtime.hasActionableAudio {
                        Button("立即同步") { perform { await runtime.retryRecordingBacklog() } }
                            .disabled(busy)
                            .accessibilityIdentifier("capture.retrySync")
                    }
                    if runtime.pendingReceiver == nil, runtime.pendingChunkCount == 0 || runtime.hasActionableAudio {
                        Text("录音会自动同步，连接恢复后继续。")
                            .font(.footnote).foregroundStyle(.secondary)
                            .accessibilityIdentifier("capture.automaticSync")
                    }
                }.padding()
            }
            .navigationTitle("录音信息")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { presentedSheet = nil }
                        .accessibilityIdentifier("capture.details.close")
                }
            }
            .containerBackground(MoMoPalette.canvas, for: .navigation)
        }
        .tint(MoMoPalette.surface)
        .foregroundStyle(MoMoPalette.ink)
    }

    private var continuityStatusLabel: String {
        guard runtime.continuityEnabled else {
            return String(localized: "地点与自动续录：已关闭")
        }
        switch runtime.continuityStatus {
        case .active:
            return runtime.latestLocationAnchor != nil
                ? String(localized: "地点与自动续录：已记录大致区域")
                : String(localized: "地点与自动续录：已开启")
        case .awaitingPermission:
            return String(localized: "地点与自动续录：等待定位授权")
        case .unavailable:
            return String(localized: "地点与自动续录：未开启（需手表定位权限）")
        case .inactive:
            return String(localized: "地点与自动续录：未开启")
        }
    }

    private var continuityStatusColor: Color {
        if !runtime.continuityEnabled || runtime.continuityStatus == .active {
            return .secondary
        }
        return .orange
    }

    private func diagnosticLabel(_ code: CaptureDiagnosticCode) -> String {
        switch code {
        case .started: String(localized: "已启动采集")
        case .paused: String(localized: "已暂停")
        case .stopped: String(localized: "已结束")
        case .lowSpace: String(localized: "空间不足停止")
        case .capacityUnavailable: String(localized: "可用空间读取失败")
        case .systemInterruption: String(localized: "系统中断")
        case .routeChanged: String(localized: "音频路由改变")
        case .mediaServicesReset: String(localized: "音频服务重置")
        case .inputOverflow: String(localized: "采样缓冲已满")
        case .discontinuousInput: String(localized: "采样不连续")
        case .inputStalled: String(localized: "未收到新的采样")
        case .startupFailed: String(localized: "启动失败")
        case .writerFailed: String(localized: "写入失败")
        case .startRequested: String(localized: "请求启动采集")
        case .firstSamples: String(localized: "收到首批采样")
        case .resumeRequested: String(localized: "请求恢复采集")
        case .resumeSucceeded: String(localized: "采集已恢复")
        case .resumeFailed: String(localized: "恢复采集失败")
        case .finalized: String(localized: "采集收尾完成")
        case .cleanupFailed: String(localized: "结束清理失败")
        case .recoveredInterrupted: String(localized: "发现上次中断")
        case .encoderStalled: String(localized: "编码进度停滞")
        case .inputEnded: String(localized: "采样流已结束")
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        actionFailure = nil
        Task { @MainActor in
            defer { busy = false }
            do { try await action() }
            catch is CancellationError {}
            catch { actionFailure = String(localized: "操作未完成：\(error.localizedDescription)") }
        }
    }

    private enum CaptureSheet: String, Identifiable {
        case details, more, diagnostics
        var id: String { rawValue }
    }
}

private struct CapturePillStyle: ViewModifier {
    let fill: Color
    let stroke: Color

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 16)
            .frame(minHeight: 34)
            .background(fill, in: Capsule())
            .overlay { Capsule().strokeBorder(stroke, lineWidth: 1) }
            .shadow(color: .black.opacity(0.17), radius: 7, x: 0, y: 3)
    }
}

/// Translucent warm-gray frosted circular button floating directly on MoMo's bright cheeks.
private struct CheekFrostedCircleButton: View {
    enum Style { case frosted, coral, subdued }

    let systemImage: String
    let size: CGFloat
    let style: Style
    let accessibilityLabel: String
    let action: () -> Void

    private var fillColor: Color {
        switch style {
        case .frosted: MoMoPeekColors.frosted.opacity(0.44)
        case .coral: MoMoPeekColors.coral.opacity(0.86)
        case .subdued: MoMoPeekColors.charcoal.opacity(0.08)
        }
    }

    private var borderColor: Color {
        switch style {
        case .frosted: .white.opacity(0.45)
        case .coral: .white.opacity(0.40)
        case .subdued: MoMoPeekColors.charcoal.opacity(0.14)
        }
    }

    private var iconColor: Color {
        style == .subdued ? MoMoPeekColors.charcoal.opacity(0.30) : .white
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(fillColor)
                    .overlay { Circle().strokeBorder(borderColor, lineWidth: 1) }
                    .shadow(color: MoMoPeekColors.charcoal.opacity(style == .subdued ? 0 : 0.08), radius: 4, x: 0, y: 2)
                Image(systemName: systemImage)
                    .font(.system(size: size * 0.44, weight: .semibold))
                    .foregroundStyle(iconColor)
            }
            .frame(width: size, height: size)
            .frame(minWidth: 42, minHeight: 42)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }
}

private struct CaptureDiagnosticHistoryView: View {
    let sessionID: UUID
    let label: @MainActor (CaptureDiagnosticCode) -> String
    let load: @MainActor () async throws -> [CaptureDiagnostic]
    @Environment(\.dismiss) private var dismiss
    @State private var events: [CaptureDiagnostic]?
    @State private var loading = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            List {
                Text("本机最多保留最近64条事件，这里只显示所选录音的记录。时间差相对此事件计算。")
                    .font(.footnote).foregroundStyle(.secondary)
                if let failure {
                    Text(failure).font(.footnote).foregroundStyle(.orange)
                    Button("重试") { Task { await reload() } }
                        .accessibilityIdentifier("capture.diagnostics.retry")
                } else if let events {
                    if events.isEmpty {
                        Text("这次录音没有保留的诊断记录。")
                            .accessibilityIdentifier("capture.diagnostics.empty")
                    }
                    ForEach(events) { event in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(label(event.code)).font(.headline)
                            Text(event.timestamp, format: .dateTime.year().month().day().hour().minute().second())
                                .font(.caption)
                            Text(event.code.rawValue).font(.caption2).foregroundStyle(.secondary)
                            if let context = event.context {
                                Text("阶段：\(phase(context))").font(.footnote)
                                Text(input(context.builtInMicrophoneSelected)).font(.footnote)
                                if let tap = context.tap {
                                    Text("采样：\(tap.receivedFrames)帧，\(tap.receivedBlocks)次；丢弃\(tap.droppedBlocks)次")
                                        .font(.caption)
                                }
                                Text("最近采样：\(age(context.tap?.lastTapUptime, at: context.uptime))")
                                    .font(.caption)
                                Text("编码进度：\(age(context.encoderProgressObservedAtUptime, at: context.uptime))")
                                    .font(.caption)
                                if let reason = context.routeChangeReason {
                                    Text("音频路由原因：\(reason)").font(.caption)
                                }
                            } else {
                                Text("阶段和输入：旧记录未保存").font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("capture.diagnostics.event.\(event.id.uuidString)")
                    }
                    Button("刷新记录") { Task { await reload() } }
                        .disabled(loading).accessibilityIdentifier("capture.diagnostics.refresh")
                } else {
                    ProgressView("正在读取诊断")
                        .multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.vertical, 8)
                }
            }
            .navigationTitle("采集诊断")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }.accessibilityIdentifier("capture.diagnostics.close")
                }
            }
            .containerBackground(MoMoPalette.canvas, for: .navigation)
        }
        .tint(MoMoPalette.surface).foregroundStyle(MoMoPalette.ink)
        .task(id: sessionID) { await reload() }
    }

    private func reload() async {
        guard !loading else { return }
        loading = true; failure = nil
        defer { loading = false }
        do {
            let values = try await load()
            try Task.checkCancellation()
            events = values
        } catch is CancellationError {
        } catch { failure = String(localized: "诊断记录暂时无法读取，请重试。") }
    }

    private func phase(_ context: CaptureDiagnosticContext) -> String {
        switch context.activity {
        case .idle: String(localized: "未采集")
        case .starting: String(localized: "正在启动")
        case .recording: String(localized: "正在采集")
        case .interrupted: String(localized: "已中断")
        case .stopped: context.intent == .paused ? String(localized: "已暂停") : String(localized: "已结束")
        case .failed: String(localized: "采集失败")
        }
    }

    private func input(_ builtIn: Bool?) -> String {
        switch builtIn {
        case true: String(localized: "输入：手表麦克风")
        case false: String(localized: "输入：非本机麦克风或不可用")
        case nil: String(localized: "输入：未记录")
        }
    }

    private func age(_ previous: TimeInterval?, at uptime: TimeInterval) -> String {
        guard let previous, previous.isFinite, uptime.isFinite,
              previous >= 0, uptime >= 0, previous <= uptime else { return String(localized: "未记录") }
        return String(localized: "\((uptime - previous).formatted(.number.precision(.fractionLength(1))))秒前")
    }
}

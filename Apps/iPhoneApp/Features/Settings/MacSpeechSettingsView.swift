import SwiftUI
import MoMoAgentClient

struct MacSpeechSettingsView: View {
    let probe: MacSpeechStatusProbe?
    let paired: Bool
    let connectionManager: PhoneMacConnectionManager
    var uploader: AudioUploadCoordinator?

    @Environment(\.scenePhase) private var scenePhase
    @State private var retryGeneration = 0
    @State private var settings = MacSpeechSettings()
    @State private var hotwordsText = ""
    @State private var showAdvanced = false
    @State private var loaded = false
    @State private var saveGeneration = 0
    @State private var error: String?

    var body: some View {
        Form {
            statusSection
            if loaded {
                preferencesSection
                advancedSection
            }
        }
        .navigationTitle("Mac 转录设置")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: connectionManager.restorationCount) {
            if case .failed = probe?.state { retryGeneration += 1 }
        }
        .task(id: scenePhase == .active ? retryGeneration : nil) {
            guard scenePhase == .active else { return }
            await reload()
        }
        .refreshable { await reload(force: true) }
        .onDisappear {
            if loaded {
                Task { await saveIfHotwordsChanged() }
            }
        }
    }

    private var statusSection: some View {
        Section {
            if let probe {
                LabeledContent("Mac", value: connectionManager.state.label)
                switch probe.state {
                case .checking:
                    LabeledContent("转录引擎") { ProgressView().accessibilityLabel("正在检查连接") }
                case .connected(let status):
                    if status.engine?.reachable != true {
                        LabeledContent("转录引擎", value: status.engine?.reachable == false
                            ? String(localized: "暂不可用") : String(localized: "状态未知"))
                        retryButton
                    } else if status.engine?.mossAvailable == false || status.engine?.redimnetAvailable == false {
                        LabeledContent("语音模型", value: String(localized: "未就绪"))
                        Text("Mac 正在下载或尚未安装 CoreML 语音模型，请在 Mac「设置 → 声纹与转录」查看下载进度。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        retryButton
                    }
                case .failed(let message):
                    LabeledContent("转录引擎", value: String(localized: "未能读取状态"))
                    Text(message).font(.footnote).foregroundStyle(MoMoPalette.failure)
                    retryButton
                }
                if let date = probe.lastResponseAt {
                    LabeledContent("上次收到响应") {
                        Text(date.formatted(date: .abbreviated, time: .standard))
                    }
                }
                if let uploader, uploader.pendingCount + uploader.failedCount > 0 {
                    LabeledContent(uploader.isUploading ? String(localized: "同步中") : String(localized: "等待同步")) {
                        Text("\(uploader.pendingCount + uploader.failedCount) 段")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    if !uploader.isUploading, uploader.failedCount > 0 {
                        Button("立即同步") {
                            if !connectionManager.permitsForegroundTransfers { connectionManager.request(.manual) }
                            uploader.retryNow()
                        }
                    }
                }
            } else {
                Label(paired ? String(localized: "转录服务未配置") : String(localized: "请先连接 Mac"), systemImage: "desktopcomputer")
                    .foregroundStyle(.secondary)
            }
            if let error {
                Text(error).font(.footnote).foregroundStyle(MoMoPalette.failure)
            }
        }
    }

    private var retryButton: some View {
        Button("重试") {
            if connectionManager.state != .ready { connectionManager.request(.manual) }
            Task { await reload(force: true) }
        }
    }

    private var preferencesSection: some View {
        Section {
            Toggle("自动转录", isOn: Binding(
                get: { !settings.paused },
                set: { active in
                    settings.paused = !active
                    Task { await save() }
                }
            ))
            Picker("语言", selection: Binding(
                get: { settings.languageHint },
                set: { val in
                    settings.languageHint = val
                    Task { await save() }
                }
            )) {
                Text("自动").tag("auto")
                Text("中文").tag("中文")
                Text("English").tag("English")
                Text("日本語").tag("日本語")
                Text("한국어").tag("한국어")
            }
            LabeledContent("热词") {
                TextField("逗号分隔", text: $hotwordsText)
                    .multilineTextAlignment(.trailing)
                    .submitLabel(.done)
                    .onSubmit { Task { await save() } }
            }
        }
    }

    private var advancedSection: some View {
        Section {
            DisclosureGroup("高级", isExpanded: $showAdvanced) {
                Picker("原音保留", selection: Binding(
                    get: { settings.audioRetentionDays },
                    set: { val in
                        settings.audioRetentionDays = val
                        Task { await save() }
                    }
                )) {
                    Text("7 天").tag(7)
                    Text("30 天").tag(30)
                    Text("90 天").tag(90)
                    Text("1 年").tag(365)
                    Text("永久").tag(0)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("语音灵敏度")
                        Spacer()
                        Text(String(format: "%.2f", settings.vadThreshold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $settings.vadThreshold, in: 0.15...0.85, step: 0.05) { editing in
                        if !editing { Task { await save() } }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("声纹严格度")
                        Spacer()
                        Text(String(format: "%.2f", settings.speakerLockThreshold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $settings.speakerLockThreshold, in: 0.40...0.80, step: 0.02) { editing in
                        if !editing { Task { await save() } }
                    }
                }

                if case .connected(let status) = probe?.state {
                    LabeledContent("原音缓存") {
                        Text(String(format: "%.1f MB", status.storage.totalMb))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func reload(force: Bool = false) async {
        guard let probe else { return }
        let previousSettings = settings
        guard let response = try? await probe.refresh(force: force), !Task.isCancelled, settings == previousSettings else { return }
        let hasHotwordDraft = loaded && parsedHotwords() != settings.customHotwords
        settings = response.settings
        if !hasHotwordDraft { hotwordsText = settings.customHotwords.joined(separator: ", ") }
        loaded = true
    }

    private func parsedHotwords() -> [String] {
        hotwordsText
            .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func saveIfHotwordsChanged() async {
        if parsedHotwords() != settings.customHotwords {
            await save()
        }
    }

    private func save() async {
        guard let probe, loaded else { return }
        error = nil
        settings.customHotwords = parsedHotwords()
        saveGeneration += 1
        let generation = saveGeneration
        let snapshot = settings
        do {
            let updated = try await probe.updateSettings(snapshot)
            guard generation == saveGeneration else { return }
            settings = updated
            hotwordsText = settings.customHotwords.joined(separator: ", ")
        } catch {
            guard generation == saveGeneration else { return }
            self.error = error.localizedDescription
        }
    }
}

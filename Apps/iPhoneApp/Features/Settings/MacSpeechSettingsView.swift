import SwiftUI
import MoMoAgentClient

@Observable @MainActor
final class MacSpeechStatusProbe {
    enum State: Equatable {
        case checking
        case connected(MacTranscriptionStatus)
        case failed(String)
    }

    private(set) var state = State.checking
    private(set) var lastResponseAt: Date?
    @ObservationIgnored private var requestID = UUID()

    func refresh(using client: AgentClient) async -> MacTranscriptionStatus? {
        let id = UUID()
        requestID = id
        if case .failed = state { state = .checking }
        do {
            let response = try await client.transcriptionStatus()
            guard !Task.isCancelled, requestID == id else { return nil }
            lastResponseAt = Date()
            state = .connected(response)
            return response
        } catch {
            guard !Task.isCancelled, requestID == id else { return nil }
            if (error as? URLError)?.code == .timedOut {
                state = .failed(String(localized: "连接超时，请重试。"))
            } else if AgentTransportFailure.isSocketOrLinkFailure(error) {
                state = .failed(String(localized: "无法连接服务。请检查网络或代理后重试。"))
            } else {
                state = .failed(error.localizedDescription)
            }
            return nil
        }
    }
}

struct MacSpeechSettingsView: View {
    let client: AgentClient?
    let paired: Bool
    let connectionState: RemoteTaskStore.ConnectionState?
    var uploader: AudioUploadCoordinator?

    @Environment(\.scenePhase) private var scenePhase
    @State private var probe = MacSpeechStatusProbe()
    @State private var retryGeneration = 0
    @State private var settings = MacSpeechSettings()
    @State private var hotwordsText = ""
    @State private var showAdvanced = false
    @State private var loaded = false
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
        .onChange(of: connectionState) { _, next in
            if next == .ready, case .failed = probe.state { retryGeneration += 1 }
        }
        .task(id: scenePhase == .active ? retryGeneration : nil) {
            guard scenePhase == .active else { return }
            await reload()
        }
        .refreshable { await reload() }
        .onDisappear {
            if loaded {
                Task { await saveIfHotwordsChanged() }
            }
        }
    }

    private var statusSection: some View {
        Section {
            if client == nil {
                Label(paired ? String(localized: "转录服务未配置") : String(localized: "请先连接 Mac"), systemImage: "desktopcomputer")
                    .foregroundStyle(.secondary)
            } else {
                switch probe.state {
                case .checking:
                    LabeledContent("Mac") { ProgressView().accessibilityLabel("正在检查连接") }
                case .connected(let status):
                    LabeledContent("Mac", value: String(localized: "已连接"))
                    if status.engine?.reachable != true {
                        LabeledContent("转录引擎", value: status.engine?.reachable == false
                            ? String(localized: "暂不可用") : String(localized: "状态未知"))
                        retryButton
                    }
                case .failed(let message):
                    LabeledContent("Mac", value: String(localized: "未能读取状态"))
                    Text(message).font(.footnote).foregroundStyle(MoMoPalette.failure)
                    if let date = probe.lastResponseAt {
                        LabeledContent("上次收到响应") {
                            Text(date.formatted(date: .abbreviated, time: .shortened))
                        }
                    }
                    retryButton
                }
                if let uploader, uploader.pendingCount > 0 {
                    LabeledContent("同步中") {
                        Text("\(uploader.pendingCount) 段")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if let error {
                Text(error).font(.footnote).foregroundStyle(MoMoPalette.failure)
            }
        }
    }

    private var retryButton: some View {
        Button("重试") { Task { await reload() } }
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
                Stepper("原音保留 \(settings.audioRetentionDays) 天", value: Binding(
                    get: { settings.audioRetentionDays },
                    set: { val in
                        settings.audioRetentionDays = val
                        Task { await save() }
                    }
                ), in: 1...365)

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

                if case .connected(let status) = probe.state {
                    LabeledContent("原音缓存") {
                        Text(String(format: "%.1f MB", status.storage.totalMb))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func reload() async {
        guard let client else { return }
        let previousSettings = settings
        guard let response = await probe.refresh(using: client), settings == previousSettings else { return }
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
        guard let client, loaded else { return }
        error = nil
        settings.customHotwords = parsedHotwords()
        do {
            settings = try await client.updateSpeechSettings(settings)
            hotwordsText = settings.customHotwords.joined(separator: ", ")
        } catch {
            self.error = error.localizedDescription
        }
    }
}

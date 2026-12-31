import SwiftUI
import MoMoAgentClient
import MoMoContracts
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

struct RemoteTaskRecoveryView: View {
    struct ConnectionStatus {
        var isConnecting: Bool = false
        var suppressCalmConnectingBanner: Bool = false
        let isWaitingForNetwork: Bool
        let isRetrying: Bool
        let isUnavailable: Bool
        let isAuthenticationRequired: Bool
        var isSilentRecovering: Bool = false
        var diagnosis: ConnectionDiagnosis? = nil
        var hostStall: HostEventLoopStall? = nil
        var onDismissHostStall: (() -> Void)? = nil

        var needsBanner: Bool {
            isConnecting || isWaitingForNetwork || isRetrying || isUnavailable || isAuthenticationRequired
        }

        /// Mac-as-Backend banner rule: only surface definite actionable outages
        /// (auth expired, offline network, or unrecoverable server unavailability).
        /// Transient connecting / background auto-retry / pending outbox states stay silent in chat.
        var showsActionableBanner: Bool {
            isAuthenticationRequired
                || isWaitingForNetwork
                || isUnavailable
        }
    }

    private struct PresentedDiagnosis: Identifiable {
        let id = UUID()
        let diagnosis: ConnectionDiagnosis
    }

    let store: RemoteTaskStore
    var connectionStatus: ConnectionStatus? = nil
    var reconnect: (() -> Void)? = nil
    var retry: (() async -> Void)? = nil
    @State private var retrying = false
    @State private var presentedDiagnosis: PresentedDiagnosis?

    private var isAuthRequired: Bool {
        store.connectionState == .authenticationRequired || connectionStatus?.isAuthenticationRequired == true
    }

    private var isWaitingForNetwork: Bool {
        !isAuthRequired && connectionStatus?.isWaitingForNetwork == true
    }

    static func shouldShowBanner(
        storeConnectionState: RemoteTaskStore.ConnectionState,
        connectionStatus: ConnectionStatus?
    ) -> Bool {
        let definiteStoreOutage = storeConnectionState == .authenticationRequired
            || storeConnectionState == .unavailable
        if let connectionStatus {
            if connectionStatus.suppressCalmConnectingBanner {
                return definiteStoreOutage || connectionStatus.showsActionableBanner
            }
            return definiteStoreOutage || connectionStatus.needsBanner
        }
        // Mac Desktop (loopback daemon): stay silent during startup/auto-retry (.retrying)
        // and only surface definite outages (.authenticationRequired / .unavailable).
        return definiteStoreOutage
    }

    private var shouldShow: Bool {
        Self.shouldShowBanner(storeConnectionState: store.connectionState, connectionStatus: connectionStatus)
    }

    var body: some View {
        VStack(spacing: 4) {
            if let stall = connectionStatus?.hostStall, !shouldShow {
                HStack(spacing: 8) {
                    Image(systemName: "cpu")
                    Text(stall.noticeTitle).lineLimit(1)
                    Spacer(minLength: 4)
                    if let dismiss = connectionStatus?.onDismissHostStall {
                        Button("知道了", action: dismiss).buttonStyle(.plain)
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .accessibilityIdentifier("remote.hostFreezeNotice")
            }
            if shouldShow {
                HStack(spacing: 10) {
                    Image(systemName: isAuthRequired ? "link.badge.plus" : "wifi.slash")
                    if isAuthRequired {
                        Text("配对已失效")
                    } else if let headline = connectionStatus?.diagnosis?.headline {
                        Text(headline).lineLimit(2)
                    } else if isWaitingForNetwork {
                        Text("等待网络")
                    } else {
                        Text("暂时无法同步")
                    }
                    Spacer(minLength: 8)
                    if let diag = connectionStatus?.diagnosis {
                        Button("诊断") { presentedDiagnosis = PresentedDiagnosis(diagnosis: diag) }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("remote.connectionDiagnosis")
                    }
                    if !isAuthRequired {
                        Button {
                            retrying = true
                            Task {
                                defer { retrying = false }
                                if let retry { await retry() }
                                else { await store.retryConnection() }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                if retrying { ProgressView().controlSize(.small) }
                                Text(retrying ? "重连中" : "重连")
                            }
                        }.disabled(retrying).accessibilityIdentifier("remote.retryConnection")
                    } else if let reconnect { Button("重新配对", action: reconnect) }
                    else {
                        #if os(macOS)
                        SettingsLink { Text("检查连接") }
                        #endif
                    }
                }.font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 20).padding(.vertical, 10)
                    .accessibilityIdentifier("remote.connectionRecovery")
            }
        }
        .sheet(item: $presentedDiagnosis) { item in
            ConnectionDiagnosisSheet(diagnosis: item.diagnosis)
        }
    }
}

private struct ConnectionDiagnosisSheet: View {
    let diagnosis: ConnectionDiagnosis
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            List {
                Section("问题定位") {
                    Text(diagnosis.headline).font(.headline)
                }
                Section("链路逐跳状态") {
                    ForEach(diagnosis.hops) { item in
                        HStack(spacing: 10) {
                            Image(systemName: iconName(for: item.result))
                                .foregroundStyle(iconColor(for: item.result))
                            Text(item.label)
                            Spacer()
                            Text(statusText(for: item.result))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if !diagnosis.steps.isEmpty {
                    Section("建议排查") {
                        ForEach(Array(diagnosis.steps.enumerated()), id: \.offset) { idx, step in
                            Text("\(idx + 1). \(step)").font(.subheadline)
                        }
                    }
                }
                if !diagnosis.facts.isEmpty {
                    Section("连接详情") {
                        ForEach(Array(diagnosis.facts.enumerated()), id: \.offset) { _, pair in
                            HStack {
                                Text(pair.0).foregroundStyle(.secondary)
                                Spacer()
                                Text(pair.1).font(.caption.monospaced())
                            }
                        }
                    }
                }
                Section {
                    Button {
                        #if canImport(UIKit)
                        UIPasteboard.general.string = diagnosis.plainTextReport
                        #elseif canImport(AppKit)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(diagnosis.plainTextReport, forType: .string)
                        #endif
                        copied = true
                    } label: {
                        Label(copied ? "已复制诊断报告" : "复制诊断报告", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                }
            }
            .navigationTitle("连接诊断")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func iconName(for result: ConnectionHopResult) -> String {
        switch result {
        case .ok: "checkmark.circle.fill"
        case .failed: "xmark.circle.fill"
        case .unchecked: "circle.dashed"
        }
    }

    private func iconColor(for result: ConnectionHopResult) -> Color {
        switch result {
        case .ok: .green
        case .failed: .red
        case .unchecked: .secondary
        }
    }

    private func statusText(for result: ConnectionHopResult) -> String {
        switch result {
        case .ok: String(localized: "正常")
        case .failed: String(localized: "异常")
        case .unchecked: String(localized: "未到达")
        }
    }
}


struct RemoteTaskControlsView: View {
    let store: RemoteTaskStore
    var viewport: CGRect = .zero
    var onControlVisibility: ((AgentRun, AgentControl, Bool) -> Void)? = nil
    var openDesktop: (() -> Void)? = nil
    var returnDesktop: (() -> Void)? = nil
    @State private var contentHeight: CGFloat = 0
    @State private var controlsViewport = CGRect.zero
    // The composer only surfaces decisions and recovery, never the execution queue.
    private var runs: [AgentRun] {
        store.sharedRuns.filter {
            !$0.isTerminal && ($0.pendingControls?.isEmpty == false ||
                ["computer", "computer_human"].contains($0.waitReason ?? ""))
        }
    }
    private var backgroundAttention: [ConversationWork] {
        store.backgroundWork.filter { work in
            guard work.isPending else { return false }
            if work.reportRetryAvailable == true && work.state != "unknown" && work.reportState != "unknown" { return true }
            return work.waitReason == "computer_human" && !runs.contains { $0.workID == work.workID }
        }
    }
    private var rejectedSupplements: [RemoteTask] {
        store.tasks.filter { task in task.deliveryFailed && task.needsReview && task.targetRunID != nil && !store.messages.contains(where: { $0.operationID == task.id }) }
    }
    private var hasControls: Bool {
        !runs.isEmpty || !backgroundAttention.isEmpty || !rejectedSupplements.isEmpty || !store.rejectedSharedSupplements.isEmpty
    }
    var body: some View {
        if hasControls {
            let visibleControls = viewport.intersection(controlsViewport)
            VStack(spacing: 8) {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(backgroundAttention) { work in
                            RemoteBackgroundWorkRow(store: store, work: work, openDesktop: openDesktop, returnDesktop: returnDesktop)
                        }
                        ForEach(runs, id: \.runID) { run in
                            if let controls = run.pendingControls, !controls.isEmpty {
                                ForEach(controls) { control in
                                    RemoteControlCard(store: store, run: run, control: control,
                                                      openDesktop: openDesktop, returnDesktop: returnDesktop)
                                        .onGeometryChange(for: Bool.self) { geometry in
                                            let frame = geometry.frame(in: .global)
                                            return !visibleControls.isEmpty && frame.height > 0 && visibleControls.contains(frame)
                                        } action: { onControlVisibility?(run, control, $0) }
                                        .onDisappear { onControlVisibility?(run, control, false) }
                                }
                            } else {
                                RemoteRunRow(store: store, run: run, openDesktop: openDesktop,
                                             returnDesktop: returnDesktop)
                            }
                        }
                        ForEach(rejectedSupplements) { task in
                            VStack(alignment: .leading, spacing: 6) {
                                Label("这条补充未应用", systemImage: "arrow.uturn.backward")
                                Text(task.input).lineLimit(2).foregroundStyle(.secondary)
                                Button("改为新消息") { store.restoreAsNewMessage(task) }
                                    .disabled(store.hasDraftContent || store.draftReplyTo != nil)
                                    .accessibilityIdentifier("remote.restoreSupplement.\(task.id)")
                            }.font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        ForEach(store.rejectedSharedSupplements) { message in
                            VStack(alignment: .leading, spacing: 6) {
                                Label("这条补充未应用", systemImage: "arrow.uturn.backward")
                                Text(message.content).lineLimit(2).foregroundStyle(.secondary)
                                Button("改为新消息") { store.restoreAsNewMessage(message) }
                                    .disabled(store.hasDraftContent || store.draftReplyTo != nil)
                            }.font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.vertical, 4)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .frame(height: min(contentHeight, 220))
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { controlsViewport = $0 }
                .scrollBounceBehavior(.basedOnSize)
                .accessibilityIdentifier("remote.taskControls")
            }.padding(.horizontal, 20)
        }
    }
}

private struct RemoteRunRow: View {
    let store: RemoteTaskStore
    let run: AgentRun
    var openDesktop: (() -> Void)?
    var returnDesktop: (() -> Void)?
    private var waitingForComputer: Bool { ["computer", "computer_human"].contains(run.waitReason ?? "") }
    private var status: LocalizedStringKey {
        if run.cancelRequested == true { return "正在停止" }
        if waitingForComputer { return "等待交还电脑" }
        if run.waitReason == "computer_task" { return "等待另一任务使用完电脑" }
        if run.status == "queued" { return "排队中" }
        return "正在处理"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(store.title(for: run)).font(.footnote.weight(.medium)).lineLimit(2)
            HStack(spacing: 12) {
                Text(status).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if waitingForComputer {
                    if let openDesktop { Button("查看电脑", action: openDesktop) }
                    if let returnDesktop { Button("交还控制权", action: returnDesktop) }
                }
            }.font(.footnote)
        }.padding(.vertical, 5).accessibilityElement(children: .contain)
            .accessibilityIdentifier("remote.task.\(run.runID)")
    }
}

private struct RemoteBackgroundWorkRow: View {
    let store: RemoteTaskStore
    let work: ConversationWork
    var openDesktop: (() -> Void)?
    var returnDesktop: (() -> Void)?
    private var stopping: Bool {
        store.isControlInFlight(work.id) || (work.cancelRequested == true && !["completed", "failed", "cancelled", "unknown"].contains(work.state))
    }
    private var status: LocalizedStringKey {
        if work.state == "cancelled" { return "已停止" }
        if work.state == "unknown" || work.reportState == "unknown" { return "结果待核对" }
        if stopping { return "正在停止" }
        if work.waitReason == "computer_human" { return "等待交还电脑" }
        if work.waitReason == "computer_task" { return "等待另一任务使用完电脑" }
        if work.state == "failed" { return "任务未完成" }
        if work.reportState == "failed" { return "结果回报未完成" }
        if ["running", "finalizing", "stalling"].contains(work.state) { return "后台进行中" }
        if work.reportState == "blocked" { return "结果已保存，等待继续" }
        return "正在整理任务结果"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: work.kind == "process" ? "terminal" : "tray").accessibilityHidden(true)
                if let title = work.title { Text(title).lineLimit(2) }
                else { Text("后台任务") }
            }.font(.footnote.weight(.medium))
            HStack {
                Text(status).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if work.waitReason == "computer_human" {
                    if let openDesktop { Button("查看电脑", action: openDesktop) }
                    if let returnDesktop { Button("交还控制权", action: returnDesktop) }
                }
                if work.reportRetryAvailable == true {
                    Button { Task { await store.retryReport(work) } } label: {
                        HStack(spacing: 5) {
                            if store.isControlInFlight(work.id) { ProgressView().controlSize(.small) }
                            Text("重新汇报")
                        }
                    }.disabled(store.isControlInFlight(work.id) || !store.canContactServer)
                        .accessibilityIdentifier("remote.retryReport.\(work.id)")
                }
            }.font(.footnote)
        }.padding(.vertical, 5).accessibilityElement(children: .contain)
            .accessibilityIdentifier("remote.work.\(work.id)")
    }
}

private struct RemoteControlCard: View {
    let store: RemoteTaskStore
    let run: AgentRun
    let control: AgentControl
    var openDesktop: (() -> Void)?
    var returnDesktop: (() -> Void)?
    @State private var answer = ""
    @State private var answerBeingSent: String?
    private var sending: Bool { store.isControlInFlight(run.runID) }
    private var computer: Bool { ["computer", "computer_human"].contains(run.waitReason ?? "") || control.kind == "computer" }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(store.title(for: run)).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
            Label(computer ? "等待交还电脑" : control.kind == "approval" ? "需要你的确认" : "需要你补充", systemImage: computer ? "desktopcomputer" : "hand.raised")
                .font(.subheadline.weight(.semibold))
            if computer {
                HStack {
                    if let openDesktop { Button("查看电脑", action: openDesktop) }
                    if let returnDesktop { Button("交还控制权", action: returnDesktop) }
                    Spacer()
                }.font(.footnote)
            } else {
                if let detail = control.question ?? control.prompt ?? control.command { Text(detail).font(.footnote).textSelection(.enabled) }
            }
            if !computer && control.kind == "approval" {
                HStack {
                    Button { send("deny") } label: {
                        HStack { if answerBeingSent == "deny" { ProgressView().controlSize(.small) }; Text("拒绝") }
                    }.accessibilityIdentifier("remote.deny.\(run.runID)")
                    if control.choices?.contains("once") == true {
                        Button { send("once") } label: {
                            Text("允许这一次")
                        }.buttonStyle(ClientPrimaryButton(isLoading: answerBeingSent == "once"))
                            .accessibilityIdentifier("remote.approve.\(run.runID)")
                    }
                }.disabled(sending || run.cancelRequested == true || !store.canContactServer)
            } else if !computer {
                HStack {
                    TextField("回复", text: $answer).textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("remote.answer.\(run.runID)")
                    Button { send(answer) } label: {
                        HStack { if answerBeingSent != nil { ProgressView().controlSize(.small) }; Text("发送") }
                    }.disabled(sending || run.cancelRequested == true || !store.canContactServer || answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("remote.submitAnswer.\(run.runID)")
                }
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
    }
    private func send(_ value: String) {
        guard !sending, answerBeingSent == nil else { return }
        answerBeingSent = value
        Task { await store.respond(run: run, control: control, answer: value); answerBeingSent = nil }
    }
}

struct AgentActiveTasksSnapshot: Equatable {
    enum Backing: Equatable {
        case work(ConversationWork)
    }

    struct Item: Identifiable, Equatable {
        let id: String
        let work: ConversationWork
        let title: String
        let statusLabel: String
        let originLabel: String?
        let dateBadge: String?
        let isCrossDaySource: Bool
        let summaryPreview: String?
        let isUrgent: Bool
        let isStopping: Bool
        let isHistorical: Bool
        let isAttention: Bool
        let isFailureAttention: Bool
        let messageID: String?
        let stepCount: Int
        let canStop: Bool
        var backing: Backing { .work(work) }
    }

    let items: [Item]
    let attentionItems: [Item]
    var runningCount: Int { items.count }
    var attentionCount: Int { attentionItems.count }
    var count: Int { attentionCount + runningCount }
    var hasAttention: Bool { attentionCount > 0 }
    var badgeText: String? {
        guard count > 0 else { return nil }
        return count > 9 ? "9+" : "\(count)"
    }

    var tooltipText: String {
        if attentionCount > 0 && runningCount > 0 {
            return String(localized: "\(attentionCount) 项等你点一下 · \(runningCount) 项进行中")
        }
        if attentionCount > 0 {
            return String(localized: "\(attentionCount) 项等你点一下")
        }
        if runningCount > 0 {
            return String(localized: "\(runningCount) 项进行中")
        }
        return String(localized: "任务")
    }

    @MainActor
    static func makeItem(from work: ConversationWork, store: RemoteTaskStore?, isRecent: Bool, isAttention: Bool = false) -> Item {
        let parent = store?.sharedRuns.first {
            (work.workID != nil && $0.workID == work.workID) || $0.runID == work.originRunID
        }
        let rawTitle = (work.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackTitle = (parent?.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = !rawTitle.isEmpty ? rawTitle : (!fallbackTitle.isEmpty ? fallbackTitle : String(localized: "后台任务"))

        let terminalStates: Set<String> = ["completed", "dropped", "failed", "interrupted", "incomplete", "cancelled", "blocked", "unknown"]
        let terminalWork = isRecent || isAttention || terminalStates.contains(work.state)
        let stopping = (store?.isControlInFlight(work.id) == true) || (work.cancelRequested == true && !terminalWork)
        let failureAttention = isAttention && work.isFailureAttention
        let urgent = isAttention || (!isRecent && (
            work.waitReason == "computer_human"
            || work.waitReason == "clarify"
            || work.state == "failed"
            || work.reportState == "failed"
        ))
        let isWaitingExternal = !isRecent && !isAttention && (
            work.waitReason == "external"
            || work.nativeState == "idle"
            || work.nativeState == "proactive:idle"
        )
        let statusLabel: String
        if stopping {
            statusLabel = String(localized: "正在停止")
        } else if isAttention {
            if work.attentionKind == "interrupted" || work.state == "interrupted" {
                statusLabel = String(localized: "重启中断")
            } else if work.attentionKind == "incomplete" || work.state == "incomplete" {
                statusLabel = String(localized: "未完整收口")
            } else if failureAttention {
                statusLabel = String(localized: "执行中断")
            } else {
                statusLabel = String(localized: "等你拍板")
            }
        } else if isRecent {
            switch work.state {
            case "dropped":
                statusLabel = String(localized: "核查跳过")
            case "cancelled":
                statusLabel = String(localized: "已停止")
            case "interrupted":
                statusLabel = String(localized: "重启中断")
            case "incomplete":
                statusLabel = String(localized: "未完整收口")
            case "failed":
                statusLabel = String(localized: "执行中断")
            case "blocked":
                statusLabel = String(localized: "等你拍板")
            default:
                statusLabel = String(localized: "已完成")
            }
        } else if work.waitReason == "computer_human" {
            statusLabel = String(localized: "等待交还电脑")
        } else if work.waitReason == "clarify" {
            statusLabel = String(localized: "等待确认")
        } else if work.state == "queued" || work.waitReason == "computer_task" {
            statusLabel = String(localized: "排队中")
        } else if work.state == "finalizing" {
            statusLabel = String(localized: "整理结果")
        } else if work.reportState == "failed" {
            statusLabel = String(localized: "结果未送达")
        } else if work.state == "failed" {
            statusLabel = String(localized: "执行中断")
        } else if isWaitingExternal {
            statusLabel = String(localized: "等待进展")
        } else {
            statusLabel = String(localized: "进行中")
        }

        let cal = Calendar.current
        let refTime = work.updatedAt ?? work.createdAt ?? Date().timeIntervalSince1970
        let refDate = Date(timeIntervalSince1970: refTime)
        var isCrossDay = false
        let dateBadge: String?
        if let recTs = work.sourceRecordedAt, recTs > 0 {
            let recDate = Date(timeIntervalSince1970: recTs)
            isCrossDay = !cal.isDate(recDate, inSameDayAs: refDate)
            dateBadge = isCrossDay
                ? String(localized: "源录音 \(AgentTaskDateFormatter.monthDay(recDate))")
                : AgentTaskDateFormatter.shortTimestamp(refDate)
        } else if let ts = work.updatedAt ?? work.createdAt, ts > 0 {
            dateBadge = AgentTaskDateFormatter.shortTimestamp(Date(timeIntervalSince1970: ts))
        } else {
            dateBadge = nil
        }

        let cleanSummary = (work.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let canStop = !isRecent && !isAttention && work.cancellable == true && !stopping && !terminalWork
        return Item(
            id: isAttention ? "att:\(work.id)" : "work:\(work.id)",
            work: work,
            title: resolvedTitle,
            statusLabel: statusLabel,
            originLabel: work.originLabel,
            dateBadge: dateBadge,
            isCrossDaySource: isCrossDay,
            summaryPreview: cleanSummary.isEmpty ? nil : cleanSummary,
            isUrgent: urgent,
            isStopping: stopping,
            isHistorical: isRecent,
            isAttention: isAttention,
            isFailureAttention: failureAttention,
            messageID: work.messageID,
            stepCount: work.stepCount ?? 0,
            canStop: canStop
        )
    }

    @MainActor
    init(store: RemoteTaskStore?) {
        guard let store else {
            self.items = []
            self.attentionItems = []
            return
        }
        let activeWorks = store.backgroundWork.filter { work in
            work.isPending && !(work.state == "cancelled" && work.reportState == "cancelled")
        }
        let activeIDs = Set(activeWorks.map(\.id))
        self.items = activeWorks.map { Self.makeItem(from: $0, store: store, isRecent: false) }
        self.attentionItems = store.attentionWork
            .filter { !activeIDs.contains($0.id) }
            .map { Self.makeItem(from: $0, store: store, isRecent: false, isAttention: true) }
    }
}

private enum AgentTaskDateFormatter {
    private static let fullFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    private static let monthDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    private static let timeOnlyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let dayShortFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd"
        return f
    }()

    static func full(_ date: Date) -> String { fullFormatter.string(from: date) }
    static func monthDay(_ date: Date) -> String { dayShortFormatter.string(from: date) }
    static func timeOnly(_ date: Date) -> String { timeOnlyFormatter.string(from: date) }

    static func shortTimestamp(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return String(timeOnlyFormatter.string(from: date).prefix(5))
        }
        return monthDayFormatter.string(from: date)
    }
}

enum ScheduledTaskPromptBuilder {
    /// Clean, human-editable draft prefilled into the Chat composer (never auto-sent).
    static func newTaskDraft() -> String {
        String(localized: "帮我建一个定时任务：每天 22:00，结合我当天的录音和记忆，")
    }

    static func adjustTaskDraft(for task: ScheduledTask) -> String {
        let title = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(localized: "帮我调整定时任务「\(title)」（当前：\(task.scheduleLabel)）：")
    }

    /// Maps transport and HTTP failures to calm, user-facing Chinese messages (never raw `NSURLErrorDomain` text).
    static func userFacingError(_ error: Error) -> String {
        if AgentTransportFailure.isSocketOrLinkFailure(error) {
            return String(localized: "暂时无法连接 Mac，请稍后重试")
        }
        if case AgentClientError.http(let status, _, _, _) = error {
            switch status {
            case 401, 403: return String(localized: "配对已失效，请重新连接")
            case 404: return String(localized: "这条定时任务已不存在")
            case 409: return String(localized: "任务正在执行中，请稍候")
            case 500...: return String(localized: "Mac 服务暂时繁忙，请稍后重试")
            default: return String(localized: "操作未完成，请稍后重试")
            }
        }
        return String(localized: "操作未完成，请稍后重试")
    }
}

enum ScheduledTaskPresentation {
    static func nextRunShortLabel(
        for task: ScheduledTask,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String? {
        guard let bucket = task.nextRunBucket(now: now, calendar: calendar) else { return nil }
        switch bucket {
        case .today(let hhmm):
            return String(localized: "今天 \(hhmm)")
        case .tomorrow(let hhmm):
            return String(localized: "明天 \(hhmm)")
        case .date(let text):
            return text
        }
    }

    static func finishedOnceOutcome(
        for task: ScheduledTask
    ) -> (label: String, icon: String, isCompleted: Bool, detailNote: String) {
        switch task.runStatus {
        case .completed:
            return (
                String(localized: "已完成"),
                "checkmark",
                true,
                String(localized: "单次任务已执行完成，无需开关")
            )
        case .skipped:
            return (
                String(localized: "已跳过"),
                "minus",
                false,
                String(localized: "单次任务已检查跳过，无需开关")
            )
        case .cancelled:
            return (
                String(localized: "已取消"),
                "minus",
                false,
                String(localized: "单次任务已取消，无需开关")
            )
        default:
            return (
                String(localized: "已过期"),
                "clock",
                false,
                String(localized: "单次任务已过期，无需开关")
            )
        }
    }
}

private struct CalmRunningDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        Circle()
            .fill(MoMoPalette.ink)
            .frame(width: 6, height: 6)
            .opacity(reduceMotion ? 0.68 : (pulse ? 0.86 : 0.28))
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
            .accessibilityHidden(true)
    }
}

struct AgentActiveTasksSheet: View {
    private enum PanelTab: String, Hashable {
        case live
        case scheduled
    }

    let store: RemoteTaskStore?
    var isPopover = false
    var isPinned: Bool? = nil
    var onTogglePin: (() -> Void)? = nil
    var onJumpToMessage: ((String) -> Void)? = nil
    var onPrefillChat: ((String) -> Void)? = nil
    var onDetailPresentedChange: ((Bool) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var activeTab: PanelTab = .live
    @State private var selectedWork: ConversationWork?
    @State private var selectedScheduledTaskID: String?
    @State private var expandedRowID: String?
    @State private var isEarlierExpanded = false
    @State private var isSkippedExpanded = false
    @State private var isFinishedOnceExpanded = false
    @State private var overviewFailed = false
    @State private var scheduledFailed = false
    @State private var scheduledRetryNonce: UInt64 = 0
    @State private var scheduledActionError: String?
    @State private var togglingTaskIDs: Set<String> = []
    @State private var deletingTaskIDs: Set<String> = []
    @State private var pendingDeleteFinishedTask: ScheduledTask?

    private var activeItems: [AgentActiveTasksSnapshot.Item] {
        let overviewActive = store?.workOverview?.active ?? []
        let liveByID = Dictionary(uniqueKeysWithValues: overviewActive.map { ($0.id, $0) })
        let baseWorks = store?.backgroundWork.filter { work in
            work.isPending && !(work.state == "cancelled" && work.reportState == "cancelled")
        } ?? []
        if baseWorks.isEmpty && !overviewActive.isEmpty {
            return overviewActive.map { AgentActiveTasksSnapshot.makeItem(from: $0, store: store, isRecent: false) }
        }
        return baseWorks.map { work in
            var merged = work
            if let rich = liveByID[work.id] {
                if merged.originLabel == nil { merged.originLabel = rich.originLabel }
                if merged.originKind == nil { merged.originKind = rich.originKind }
                if merged.sourceRecordedAt == nil { merged.sourceRecordedAt = rich.sourceRecordedAt }
                if merged.createdAt == nil { merged.createdAt = rich.createdAt }
                if merged.updatedAt == nil { merged.updatedAt = rich.updatedAt }
                if merged.summary == nil { merged.summary = rich.summary }
                if merged.messageID == nil { merged.messageID = rich.messageID }
                if merged.stepCount == nil { merged.stepCount = rich.stepCount }
            }
            return AgentActiveTasksSnapshot.makeItem(from: merged, store: store, isRecent: false)
        }
    }

    private var attentionItems: [AgentActiveTasksSnapshot.Item] {
        let activeIDs = Set(activeItems.map { $0.work.id })
        return (store?.attentionWork ?? [])
            .filter { !activeIDs.contains($0.id) }
            .map { AgentActiveTasksSnapshot.makeItem(from: $0, store: store, isRecent: false, isAttention: true) }
    }

    private var recentItems: [AgentActiveTasksSnapshot.Item] {
        let excludedIDs = Set(activeItems.map { $0.work.id }).union(attentionItems.map { $0.work.id })
        return (store?.workOverview?.recent ?? [])
            .filter { !excludedIDs.contains($0.id) && $0.state != "dropped" }
            .map { AgentActiveTasksSnapshot.makeItem(from: $0, store: store, isRecent: true) }
    }

    private var todayDoneItems: [AgentActiveTasksSnapshot.Item] {
        let cal = Calendar.current
        return recentItems.filter { item in
            guard let ts = item.work.updatedAt ?? item.work.createdAt, ts > 0 else { return true }
            return cal.isDateInToday(Date(timeIntervalSince1970: ts))
        }
    }

    private var earlierDoneItems: [AgentActiveTasksSnapshot.Item] {
        let cal = Calendar.current
        return recentItems.filter { item in
            guard let ts = item.work.updatedAt ?? item.work.createdAt, ts > 0 else { return false }
            return !cal.isDateInToday(Date(timeIntervalSince1970: ts))
        }
    }

    private var skippedItems: [AgentActiveTasksSnapshot.Item] {
        let activeIDs = Set(activeItems.map { $0.work.id })
        var seen = Set<String>()
        var combined: [ConversationWork] = []
        let overview = store?.workOverview
        for work in (overview?.skipped ?? []) + (overview?.recent ?? []).filter({ $0.state == "dropped" }) {
            guard !activeIDs.contains(work.id), seen.insert(work.id).inserted else { continue }
            combined.append(work)
        }
        return combined.map { AgentActiveTasksSnapshot.makeItem(from: $0, store: store, isRecent: true) }
    }

    private var scheduledTasks: [ScheduledTask] {
        store?.scheduledTasks ?? []
    }

    private var activeScheduledTasks: [ScheduledTask] {
        scheduledTasks.filter { !$0.isFinishedOnce }
    }

    private var finishedOnceScheduledTasks: [ScheduledTask] {
        scheduledTasks.filter(\.isFinishedOnce)
    }

    private func activeScheduledSectionTitle(for activeTasks: [ScheduledTask]) -> LocalizedStringKey {
        if activeTasks.allSatisfy({ !$0.isOnce }) {
            return "周期任务"
        }
        if activeTasks.allSatisfy(\.isOnce) {
            return "待触发提醒"
        }
        return "定时任务"
    }

    private var selectedScheduledTask: ScheduledTask? {
        guard let id = selectedScheduledTaskID else { return nil }
        return scheduledTasks.first(where: { $0.id == id })
    }

    private var isDetailPresented: Bool {
        selectedWork != nil || selectedScheduledTask != nil
    }

    private var liveBadgeCount: Int {
        attentionItems.count + activeItems.count
    }

    var body: some View {
        Group {
            if let work = selectedWork {
                AgentTaskDetailView(
                    store: store,
                    initialWork: work,
                    isPopover: isPopover,
                    onJumpToMessage: onJumpToMessage,
                    onBack: { selectedWork = nil },
                    onDismissSheet: { dismiss() }
                )
            } else if let task = selectedScheduledTask {
                ScheduledTaskDetailView(
                    store: store,
                    task: task,
                    isPopover: isPopover,
                    onPrefillChat: onPrefillChat,
                    onOpenLiveTab: {
                        selectedScheduledTaskID = nil
                        activeTab = .live
                    },
                    onBack: { selectedScheduledTaskID = nil },
                    onDismissSheet: { dismiss() }
                )
            } else {
                listSurface
            }
        }
        .onChange(of: isDetailPresented) { _, isDetail in
            onDetailPresentedChange?(isDetail)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activeTasks.panel")
    }

    private var listSurface: some View {
        Group {
            switch activeTab {
            case .live:
                liveTabContent
            case .scheduled:
                scheduledTabContent
            }
        }
        .phoneScrollHeader {
            VStack(spacing: 0) {
                headerBar
                Rectangle().fill(MoMoPalette.borderSubtle).frame(height: 0.5)
            }
        }
        .phonePageSurface(background: MoMoPalette.sheetBackdrop)
        .task(id: store.map(ObjectIdentifier.init)) {
            overviewFailed = false
            guard let store else { return }
            while !Task.isCancelled {
                do {
                    try await store.refreshWorkOverview()
                    overviewFailed = false
                } catch {
                    guard !Task.isCancelled else { return }
                    overviewFailed = true
                }
                do { try await Task.sleep(for: .milliseconds(3200)) } catch { return }
            }
        }
        .task(id: "\(store.map { ObjectIdentifier($0).hashValue } ?? 0)-\(activeTab.rawValue)-\(store?.connectionState.rawValue ?? "none")-\(store?.connectionReadyRevision ?? 0)-\(scheduledRetryNonce)") {
            guard let store, store.canContactServer else { return }
            guard activeTab == .scheduled || !store.scheduledTasksLoaded else { return }
            if store.connectionState == .ready, !store.scheduledTasksLoaded {
                scheduledFailed = false
            }
            while !Task.isCancelled {
                do {
                    try await store.refreshScheduledTasks()
                    scheduledFailed = false
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    if !store.scheduledTasksLoaded {
                        scheduledFailed = true
                    }
                    do { try await Task.sleep(for: .milliseconds(3200)) } catch { return }
                }
            }
        }
    }

    @ViewBuilder
    private var liveTabContent: some View {
        let attention = self.attentionItems
        let running = self.activeItems
        let todayDone = self.todayDoneItems
        let earlierDone = self.earlierDoneItems
        let skipped = self.skippedItems

        if attention.isEmpty && running.isEmpty && todayDone.isEmpty && earlierDone.isEmpty && skipped.isEmpty {
            emptyState
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !attention.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            sectionTitle("等你点一下 · \(attention.count)", isAttention: true)
                            ForEach(Array(attention.enumerated()), id: \.element.id) { idx, item in
                                if idx > 0 { insetHairline }
                                AttentionTaskRow(
                                    store: store,
                                    item: item,
                                    expanded: expandedRowID == item.id,
                                    onToggleExpand: {
                                        withAnimation(.easeOut(duration: 0.16)) {
                                            expandedRowID = expandedRowID == item.id ? nil : item.id
                                        }
                                    },
                                    onJumpToMessage: { msgID in
                                        onJumpToMessage?(msgID)
                                    },
                                    onSelectDetail: { selectedWork = item.work }
                                )
                            }
                        }
                        .padding(.top, 8)
                        .padding(.bottom, 4)

                        Rectangle().fill(MoMoPalette.line).frame(height: 0.5)
                            .padding(.vertical, 6)
                    }

                    VStack(alignment: .leading, spacing: 0) {
                        sectionTitle("今日脉络", isAttention: false)
                        let stream = running + todayDone
                        if stream.isEmpty {
                            Text("今天还没有进行中或已完成的记录")
                                .font(.system(size: 12.5))
                                .foregroundStyle(MoMoPalette.tertiaryInk)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 14)
                        } else {
                            ForEach(Array(stream.enumerated()), id: \.element.id) { idx, item in
                                if idx > 0 { insetHairline }
                                StreamTaskRow(
                                    store: store,
                                    item: item,
                                    onSelect: { selectedWork = item.work }
                                )
                            }
                        }
                    }
                    .padding(.top, attention.isEmpty ? 8 : 2)

                    if !earlierDone.isEmpty || !skipped.isEmpty {
                        Rectangle().fill(MoMoPalette.line).frame(height: 0.5)
                            .padding(.top, 10)
                            .padding(.bottom, 4)

                        if !earlierDone.isEmpty {
                            quietDisclosureHeader(
                                title: "更早 · \(earlierDone.count) 项已完成",
                                isExpanded: $isEarlierExpanded,
                                id: "activeTasks.earlier"
                            )
                            if isEarlierExpanded {
                                ForEach(Array(earlierDone.enumerated()), id: \.element.id) { idx, item in
                                    if idx > 0 { insetHairline }
                                    StreamTaskRow(
                                        store: store,
                                        item: item,
                                        onSelect: { selectedWork = item.work }
                                    )
                                }
                            }
                        }

                        if !skipped.isEmpty {
                            quietDisclosureHeader(
                                title: "核查跳过 · \(skipped.count)",
                                isExpanded: $isSkippedExpanded,
                                id: "activeTasks.skippedCategory"
                            )
                            if isSkippedExpanded {
                                ForEach(skipped) { item in
                                    Button {
                                        selectedWork = item.work
                                    } label: {
                                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                                            Text(item.summaryPreview.map { "\(item.title) · \($0)" } ?? item.title)
                                                .font(.system(size: 12))
                                                .foregroundStyle(MoMoPalette.tertiaryInk)
                                                .lineLimit(1)
                                            Spacer(minLength: 8)
                                            if let time = item.dateBadge {
                                                Text(time)
                                                    .font(.system(size: 11).monospacedDigit())
                                                    .foregroundStyle(MoMoPalette.tertiaryInk)
                                            }
                                        }
                                        .padding(.leading, 36)
                                        .padding(.trailing, 16)
                                        .padding(.vertical, 6)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
                .padding(.bottom, 14)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var insetHairline: some View {
        Rectangle()
            .fill(MoMoPalette.line)
            .frame(height: 0.5)
            .padding(.leading, 40)
            .padding(.trailing, 16)
    }

    private func quietDisclosureHeader(title: String, isExpanded: Binding<Bool>, id: String) -> some View {
        Button {
            withAnimation(.easeOut(duration: 0.16)) {
                isExpanded.wrappedValue.toggle()
            }
        } label: {
            HStack {
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(MoMoPalette.tertiaryInk)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(MoMoPalette.tertiaryInk)
                    .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    @ViewBuilder
    private var scheduledTabContent: some View {
        let tasks = scheduledTasks
        let activeTasks = activeScheduledTasks
        let finishedOnce = finishedOnceScheduledTasks
        let enabledCount = activeTasks.filter(\.enabled).count
        if tasks.isEmpty {
            scheduledEmptyState
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let err = scheduledActionError, !err.isEmpty {
                        HStack(spacing: 8) {
                            Text(err)
                                .font(.system(size: 12))
                                .foregroundStyle(MoMoPalette.failure)
                            Spacer(minLength: 4)
                            Button("知道了") { scheduledActionError = nil }
                                .font(.system(size: 11, weight: .medium))
                                .buttonStyle(.plain)
                                .foregroundStyle(MoMoPalette.muted)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(
                            MoMoPalette.failureBackground,
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                        )
                        .padding(.horizontal, 14)
                        .padding(.top, 12)
                    }

                    if !activeTasks.isEmpty {
                        HStack(alignment: .firstTextBaseline) {
                            Text(activeScheduledSectionTitle(for: activeTasks))
                                .font(.system(size: isPopover ? 11.5 : 12, weight: .semibold))
                                .foregroundStyle(MoMoPalette.tertiaryInk)
                            Spacer(minLength: 8)
                            Text("已启用 \(enabledCount) / \(activeTasks.count)")
                                .font(.system(size: isPopover ? 11.5 : 12, weight: .medium).monospacedDigit())
                                .foregroundStyle(MoMoPalette.tertiaryInk)
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 14)
                        .padding(.bottom, 7)

                        ScheduledGroupedCard(isPopover: isPopover) {
                            ForEach(Array(activeTasks.enumerated()), id: \.element.id) { idx, task in
                                if idx > 0 {
                                    Rectangle()
                                        .fill(MoMoPalette.borderSubtle)
                                        .frame(height: 0.5)
                                        .padding(.horizontal, 14)
                                }
                                ScheduledTaskItemRow(
                                    task: task,
                                    busy: togglingTaskIDs.contains(task.id),
                                    canContactServer: store?.canContactServer == true,
                                    isPopover: isPopover,
                                    onSelect: { selectedScheduledTaskID = task.id },
                                    onToggle: { enabled in
                                        guard let store else { return }
                                        togglingTaskIDs.insert(task.id)
                                        scheduledActionError = nil
                                        Task {
                                            defer { togglingTaskIDs.remove(task.id) }
                                            do {
                                                try await store.toggleScheduledTask(task, enabled: enabled)
                                            } catch {
                                                scheduledActionError = ScheduledTaskPromptBuilder.userFacingError(error)
                                            }
                                        }
                                    }
                                )
                            }
                        }
                        .padding(.horizontal, 14)
                    } else {
                        Text("当前没有启用中的定时任务")
                            .font(.system(size: isPopover ? 12.5 : 13))
                            .foregroundStyle(MoMoPalette.muted)
                            .padding(.horizontal, 20)
                            .padding(.top, 16)
                            .padding(.bottom, 4)
                    }

                    if !finishedOnce.isEmpty {
                        Button {
                            withAnimation(.easeOut(duration: 0.16)) {
                                isFinishedOnceExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Text("已结束单次 · \(finishedOnce.count)")
                                    .font(.system(size: isPopover ? 12 : 12.5, weight: .medium).monospacedDigit())
                                    .foregroundStyle(MoMoPalette.tertiaryInk)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(MoMoPalette.tertiaryInk)
                                    .rotationEffect(.degrees(isFinishedOnceExpanded ? 90 : 0))
                            }
                            .padding(.horizontal, 20)
                            .padding(.top, 16)
                            .padding(.bottom, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("activeTasks.scheduled.finishedOnceToggle")

                        if isFinishedOnceExpanded {
                            ScheduledGroupedCard(isPopover: isPopover) {
                                ForEach(Array(finishedOnce.enumerated()), id: \.element.id) { idx, task in
                                    if idx > 0 {
                                        Rectangle()
                                            .fill(MoMoPalette.borderSubtle)
                                            .frame(height: 0.5)
                                            .padding(.horizontal, 14)
                                    }
                                    FinishedOnceScheduledTaskRow(
                                        task: task,
                                        deleting: deletingTaskIDs.contains(task.id),
                                        canContactServer: store?.canContactServer == true,
                                        isPopover: isPopover,
                                        onSelect: { selectedScheduledTaskID = task.id },
                                        onRequestDelete: { pendingDeleteFinishedTask = task }
                                    )
                                }
                            }
                            .padding(.horizontal, 14)
                            .transition(.opacity)
                        }
                    }

                    if onPrefillChat != nil {
                        Text("在聊天里直接告诉 MoMo 即可新建、改时间或调整内容。")
                            .font(.system(size: isPopover ? 11.5 : 12))
                            .foregroundStyle(MoMoPalette.tertiaryInk)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 22)
                            .padding(.top, 18)
                            .padding(.bottom, 10)
                    }
                }
                .padding(.bottom, 14)
            }
            .scrollBounceBehavior(.basedOnSize)
            .confirmationDialog(
                "删除这条定时任务？",
                isPresented: Binding(
                    get: { pendingDeleteFinishedTask != nil },
                    set: { if !$0 { pendingDeleteFinishedTask = nil } }
                ),
                titleVisibility: .visible,
                presenting: pendingDeleteFinishedTask
            ) { target in
                Button("删除", role: .destructive) {
                    deleteFinishedOnceTask(target)
                }
                Button("取消", role: .cancel) {}
            } message: { target in
                Text("删除后将移除历史记录「\(target.title)」，已推送的聊天记录不会受影响。")
            }
        }
    }

    private func deleteFinishedOnceTask(_ task: ScheduledTask) {
        guard let store else { return }
        deletingTaskIDs.insert(task.id)
        scheduledActionError = nil
        Task {
            defer { deletingTaskIDs.remove(task.id) }
            do {
                try await store.deleteScheduledTask(id: task.id)
            } catch {
                scheduledActionError = ScheduledTaskPromptBuilder.userFacingError(error)
            }
        }
    }

    private var scheduledEmptyState: some View {
        VStack(spacing: 12) {
            if scheduledFailed && store?.scheduledTasksLoaded != true || store?.canContactServer != true {
                Text("暂时无法同步")
                    .font(.system(size: 13.5))
                    .foregroundStyle(MoMoPalette.muted)
                if let store, store.canContactServer {
                    Button("重试") {
                        scheduledFailed = false
                        scheduledRetryNonce &+= 1
                    }
                    .font(.system(size: 13, weight: .medium))
                    .buttonStyle(.plain)
                    .foregroundStyle(MoMoPalette.ink)
                }
            } else if store?.scheduledTasksLoaded != true {
                Text("同步中…")
                    .font(.system(size: 13.5))
                    .foregroundStyle(MoMoPalette.muted)
            } else {
                Text("还没有定时任务")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(MoMoPalette.muted)
                if let onPrefillChat {
                    Button {
                        onPrefillChat(ScheduledTaskPromptBuilder.newTaskDraft())
                    } label: {
                        Text("+ 新建定时")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(MoMoPalette.canvas)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(MoMoPalette.ink, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("activeTasks.scheduled.emptyNew")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(28)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activeTasks.scheduled.empty")
    }

    private func sectionTitle(_ title: String, isAttention: Bool) -> some View {
        Text(title)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(isAttention ? MoMoPalette.amberText : MoMoPalette.tertiaryInk)
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 6)
    }

    private var headerBar: some View {
        let enabledScheduledCount = activeScheduledTasks.filter(\.enabled).count
        return HStack(spacing: 10) {
            HStack(spacing: 2) {
                segmentTab(
                    tab: .live,
                    title: "动态",
                    badge: liveBadgeCount > 0 ? "\(liveBadgeCount)" : nil,
                    id: "activeTasks.tab.live"
                )
                segmentTab(
                    tab: .scheduled,
                    title: "定时",
                    badge: enabledScheduledCount > 0 ? "\(enabledScheduledCount)" : nil,
                    id: "activeTasks.tab.scheduled"
                )
            }
            .padding(3)
            .background(MoMoPalette.sheetPill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            Spacer(minLength: 8)

            if activeTab == .scheduled, let onPrefillChat {
                Button {
                    onPrefillChat(ScheduledTaskPromptBuilder.newTaskDraft())
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: isPopover ? 11 : 12, weight: .semibold))
                        Text("新建")
                            .font(.system(size: isPopover ? 12 : 12.5, weight: .medium))
                    }
                    .foregroundStyle(MoMoPalette.ink)
                    .padding(.horizontal, isPopover ? 9 : 11)
                    .frame(height: isPopover ? 26 : 30)
                    .background(MoMoPalette.sheetPill, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("新建定时任务")
                .accessibilityIdentifier("activeTasks.scheduled.new")
            }

            if let onTogglePin {
                let pinned = isPinned == true
                Button(action: onTogglePin) {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(pinned ? MoMoPalette.ink : MoMoPalette.tertiaryInk)
                        .frame(width: 26, height: 26)
                        .background(pinned ? MoMoPalette.activeFill : Color.clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(pinned ? "恢复轻浮层" : "固定到右侧")
                .accessibilityLabel(pinned ? "恢复轻浮层" : "固定到右侧")
                .accessibilityIdentifier("activeTasks.pin")
            } else if !isPopover {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MoMoPalette.muted)
                        .frame(width: 30, height: 30)
                        .background(MoMoPalette.sheetPill, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
                .accessibilityIdentifier("activeTasks.close")
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, isPopover ? 10 : 10)
        .padding(.bottom, 10)
    }

    private func segmentTab(tab: PanelTab, title: LocalizedStringKey, badge: String?, id: String) -> some View {
        let selected = activeTab == tab
        return Button {
            withAnimation(.easeOut(duration: 0.16)) {
                activeTab = tab
            }
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: isPopover ? 12.5 : 13.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? MoMoPalette.ink : MoMoPalette.muted)
                if let badge {
                    Text(badge)
                        .font(.system(size: isPopover ? 11 : 11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(selected ? MoMoPalette.muted : MoMoPalette.tertiaryInk)
                }
            }
            .padding(.horizontal, isPopover ? 10 : 12)
            .padding(.vertical, isPopover ? 4.5 : 5.5)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                        .fill(MoMoPalette.sheetSegmentActive)
                        .shadow(
                            color: colorScheme == .dark ? .clear : Color.black.opacity(0.08),
                            radius: 2,
                            x: 0,
                            y: 1
                        )
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 7.5, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            if overviewFailed || store?.canContactServer != true {
                Text("暂时无法同步")
                    .font(.system(size: 13.5))
                    .foregroundStyle(MoMoPalette.muted)
            } else if store?.workOverview == nil {
                Text("同步中…")
                    .font(.system(size: 13.5))
                    .foregroundStyle(MoMoPalette.muted)
            } else {
                Text("今天还没有任务记录")
                    .font(.system(size: 13.5))
                    .foregroundStyle(MoMoPalette.tertiaryInk)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(28)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("activeTasks.empty")
    }
}

private struct AttentionTaskRow: View {
    let store: RemoteTaskStore?
    let item: AgentActiveTasksSnapshot.Item
    let expanded: Bool
    let onToggleExpand: () -> Void
    let onJumpToMessage: (String) -> Void
    let onSelectDetail: () -> Void
    @State private var hovered = false

    private var busy: Bool {
        store?.isControlInFlight(item.work.id) == true
    }

    private var showSecondary: Bool {
        hovered || expanded
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                Circle()
                    .fill(item.isFailureAttention ? MoMoPalette.failure : MoMoPalette.amberDot)
                    .frame(width: 6, height: 6)
                    .padding(.top, 6)
                    .frame(width: 14)
                    .accessibilityHidden(true)

                Button(action: onToggleExpand) {
                    VStack(alignment: .leading, spacing: 2.5) {
                        Text(item.title)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(MoMoPalette.ink)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(item.summaryPreview ?? item.statusLabel)
                            .font(.system(size: 12))
                            .foregroundStyle(MoMoPalette.muted)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if item.isFailureAttention {
                    Button {
                        guard let store else { return }
                        Task { await store.retryBackgroundWork(item.work, fresh: false) }
                    } label: {
                        Text("接着跑")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(MoMoPalette.canvas)
                            .padding(.horizontal, 11)
                            .frame(height: 25)
                            .background(MoMoPalette.ink, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(busy || store?.canContactServer != true)
                    .accessibilityIdentifier("activeTasks.resume.\(item.id)")
                } else {
                    Button {
                        if let msgID = item.messageID, !msgID.isEmpty {
                            onJumpToMessage(msgID)
                        } else {
                            onSelectDetail()
                        }
                    } label: {
                        Text("去拍板")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(MoMoPalette.canvas)
                            .padding(.horizontal, 11)
                            .frame(height: 25)
                            .background(MoMoPalette.ink, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("activeTasks.decide.\(item.id)")
                }
            }

            if showSecondary {
                HStack(spacing: 14) {
                    if item.isFailureAttention, let msgID = item.messageID, !msgID.isEmpty {
                        secondaryLink("回原消息") { onJumpToMessage(msgID) }
                    }
                    if item.isFailureAttention {
                        secondaryLink("从头重跑") {
                            guard let store else { return }
                            Task { await store.retryBackgroundWork(item.work, fresh: true) }
                        }
                    }
                    secondaryLink("先搁置") {
                        guard let store else { return }
                        Task { await store.dismissWorkAttention(item.work) }
                    }
                    if !item.work.id.hasPrefix("choice:") {
                        secondaryLink("详情", action: onSelectDetail)
                    }
                }
                .padding(.leading, 24)
                .padding(.top, 7)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(hovered ? MoMoPalette.hoverFill : Color.clear)
        #if os(macOS)
        .onHover { isHovering in
            withAnimation(.easeOut(duration: 0.14)) { hovered = isHovering }
        }
        #endif
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activeTasks.attention.\(item.id)")
    }

    private func secondaryLink(_ label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(MoMoPalette.muted)
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }
}

private struct StreamTaskRow: View {
    let store: RemoteTaskStore?
    let item: AgentActiveTasksSnapshot.Item
    let onSelect: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                if !item.isHistorical {
                    CalmRunningDot()
                        .padding(.top, 6)
                } else {
                    Image(systemName: item.work.state == "cancelled" ? "minus" : "checkmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MoMoPalette.tertiaryInk)
                        .padding(.top, 4)
                }
            }
            .frame(width: 14)
            .accessibilityHidden(true)

            Button(action: onSelect) {
                VStack(alignment: .leading, spacing: 2.5) {
                    Text(item.title)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(MoMoPalette.ink)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(item.summaryPreview ?? item.statusLabel)
                        .font(.system(size: 12))
                        .foregroundStyle(MoMoPalette.muted)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(item.title)，\(item.statusLabel)")

            if item.canStop, let store, hovered {
                Button {
                    Task { await store.cancelBackgroundWork(item.work) }
                } label: {
                    Text("停止")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(MoMoPalette.ink)
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                        .background(MoMoPalette.activeFill, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!store.canContactServer || item.isStopping)
                .accessibilityIdentifier("activeTasks.stop.\(item.id)")
            } else if let time = item.dateBadge {
                Text(time)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(MoMoPalette.tertiaryInk)
                    .padding(.top, 2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(hovered ? MoMoPalette.hoverFill : Color.clear)
        #if os(macOS)
        .onHover { isHovering in
            withAnimation(.easeOut(duration: 0.12)) { hovered = isHovering }
        }
        #endif
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activeTasks.item.\(item.id)")
    }
}

enum AgentWorkLinkResolver {
    static func isWorkURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "momoagent" && url.host?.lowercased() == "work"
    }

    static func workID(from url: URL) -> String? {
        guard isWorkURL(url) else { return nil }
        let rawPath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let decoded = (rawPath.removingPercentEncoding ?? rawPath).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !decoded.isEmpty,
              decoded.count <= 200,
              !decoded.contains("/"),
              !decoded.contains("\\"),
              !decoded.contains(".."),
              decoded.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else {
            return nil
        }
        return decoded
    }
}

struct PresentedWorkDetail: Identifiable, Equatable {
    let id: String
    var title: String? = nil
    var status: String? = nil

    @MainActor
    static func resolve(_ workID: String, in store: RemoteTaskStore?) -> PresentedWorkDetail {
        if let ref = store?.displayMessages.last(where: { $0.workRef?.id == workID })?.workRef {
            return PresentedWorkDetail(id: workID, title: ref.title, status: ref.status)
        }
        if let work = store?.backgroundWork.first(where: { $0.id == workID }) {
            return PresentedWorkDetail(id: workID, title: work.title, status: work.state)
        }
        return PresentedWorkDetail(id: workID)
    }
}

struct AgentTaskDetailView: View {
    let store: RemoteTaskStore?
    let initialWork: ConversationWork
    let isPopover: Bool
    let onJumpToMessage: ((String) -> Void)?
    let onBack: (() -> Void)?
    let onDismissSheet: () -> Void

    @State private var detail: ConversationWorkDetail?
    @State private var loading = true
    @State private var loadError: String?
    @State private var stopping = false
    @State private var retrying = false
    @State private var previewAttachment: AgentAttachment?
    @State private var isActivitiesExpanded = false

    init(
        store: RemoteTaskStore?,
        initialWork: ConversationWork,
        isPopover: Bool = false,
        onJumpToMessage: ((String) -> Void)? = nil,
        onBack: (() -> Void)? = nil,
        onDismissSheet: @escaping () -> Void
    ) {
        self.store = store
        self.initialWork = initialWork
        self.isPopover = isPopover
        self.onJumpToMessage = onJumpToMessage
        self.onBack = onBack
        self.onDismissSheet = onDismissSheet
    }

    init(
        store: RemoteTaskStore?,
        workID: String,
        title: String? = nil,
        status: String? = nil,
        isPopover: Bool = false,
        onJumpToMessage: ((String) -> Void)? = nil,
        onDismissSheet: @escaping () -> Void
    ) {
        var placeholder = ConversationWork(
            id: workID,
            state: status ?? "completed",
            reportState: "reported"
        )
        placeholder.title = title
        self.init(
            store: store,
            initialWork: placeholder,
            isPopover: isPopover,
            onJumpToMessage: onJumpToMessage,
            onBack: nil,
            onDismissSheet: onDismissSheet
        )
    }

    private var effectiveTitle: String {
        detail?.title ?? initialWork.title ?? String(localized: "后台任务")
    }

    private var effectiveStatus: String {
        detail?.status ?? initialWork.state
    }

    private var effectiveStatusLabel: String {
        if stopping || store?.isControlInFlight(initialWork.id) == true {
            return String(localized: "正在停止")
        }
        if let detail { return detail.statusLabel }
        switch initialWork.state {
        case "interrupted": return String(localized: "重启中断")
        case "incomplete": return String(localized: "未完整收口")
        case "failed": return String(localized: "执行中断")
        case "blocked": return String(localized: "等你拍板")
        default: return initialWork.isPending ? String(localized: "进行中") : String(localized: "已结束")
        }
    }

    private var canResume: Bool {
        detail?.canResume ?? initialWork.isFailureAttention
    }

    private var effectiveMessageID: String? {
        let raw = (detail?.messageID ?? initialWork.messageID)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? nil : raw
    }

    private var isActive: Bool {
        detail?.isActive ?? initialWork.isPending
    }

    private var canStop: Bool {
        guard let store, store.canContactServer, !stopping, !store.isControlInFlight(initialWork.id) else { return false }
        if let detail { return detail.cancellable && detail.isActive }
        return initialWork.cancellable == true && initialWork.isPending
    }

    private var currentRunningActivity: ConversationWorkDetail.ActivityItem? {
        detail?.activities.last(where: { $0.status == "running" })
    }

    private var resolvedDetailedReport: String? {
        let full = detail?.fullReport?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !full.isEmpty { return full }
        let summary = (detail?.summary ?? initialWork.summary)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return summary.isEmpty ? nil : summary
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                overviewSection

                if let question = detail?.attentionQuestion, !question.isEmpty {
                    detailSection(title: "等待确认") {
                        Text(question)
                            .font(.system(size: 13))
                            .foregroundStyle(MoMoPalette.ink)
                            .textSelection(.enabled)
                    }
                }

                if isActive {
                    liveStepBanner
                }

                if let reportMarkdown = resolvedDetailedReport, !reportMarkdown.isEmpty {
                    detailSection(title: "现场与结果") {
                        MarkdownReadingView(
                            markdown: reportMarkdown,
                            accessibilityID: "activeTasks.detail.report"
                        )
                    }
                }

                if let files = detail?.worktreeFiles, !files.isEmpty {
                    detailSection(title: "关联产物与工作区") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(files, id: \.self) { file in
                                    Text(file)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(MoMoPalette.muted)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3.5)
                                        .background(MoMoPalette.hoverFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                }
                            }
                        }
                    }
                }

                if let attachments = detail?.attachments, !attachments.isEmpty {
                    deliverablesCard(attachments)
                }

                if detail?.scope != nil || detail?.triggerPreview != nil {
                    dispatchMandateCard
                }

                if let todos = detail?.todos, !todos.isEmpty {
                    todosCard(todos)
                }

                activitiesCard
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
        }
        .scrollBounceBehavior(.basedOnSize)
        .phoneScrollHeader {
            VStack(spacing: 0) {
                detailHeaderBar
                Rectangle().fill(MoMoPalette.line).frame(height: 0.5)
            }
        }
        .phonePageSurface(background: isPopover ? MoMoPalette.pane : MoMoPalette.paper)
        .clientAttachmentPreviewPresenter($previewAttachment, store: store)
        .task(id: initialWork.id) {
            isActivitiesExpanded = false
            await fetchDetail()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if Task.isCancelled { break }
                if let detail, !detail.isActive && !stopping {
                    break
                }
                await fetchDetail()
            }
        }
    }

    private func fetchDetail() async {
        guard let store else {
            loading = false
            return
        }
        do {
            let loaded = try await store.fetchWorkDetail(id: initialWork.id)
            detail = loaded
            loadError = nil
        } catch {
            if detail == nil {
                loadError = error.localizedDescription
            }
        }
        loading = false
    }

    private var detailHeaderBar: some View {
        HStack(spacing: 10) {
            if let onBack {
                Button(action: onBack) {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text("返回")
                            .font(.system(size: 13.5, weight: .medium))
                    }
                    .foregroundStyle(MoMoPalette.ink)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("activeTasks.detail.back")
            } else {
                Text("任务详情")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(MoMoPalette.ink)
            }

            Spacer()

            if !isPopover {
                Button(action: onDismissSheet) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(MoMoPalette.tertiaryInk)
                        .frame(width: 28, height: 28)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var overviewSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(effectiveTitle)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(MoMoPalette.ink)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                Text(effectiveStatusLabel)
                    .foregroundStyle(canResume ? MoMoPalette.failure : (effectiveStatus == "blocked" ? MoMoPalette.amberText : MoMoPalette.muted))
                if let ts = detail?.updatedAt ?? detail?.createdAt ?? initialWork.updatedAt ?? initialWork.createdAt, ts > 0 {
                    Text("·")
                    Text(AgentTaskDateFormatter.shortTimestamp(Date(timeIntervalSince1970: ts)))
                }
                if let detail, detail.stepCount > 0 {
                    Text("·")
                    Text("\(detail.stepCount) 步")
                }
                if let origin = detail?.originLabel ?? initialWork.originLabel, !origin.isEmpty {
                    Text("·")
                    Text(origin)
                }
            }
            .font(.system(size: 12).monospacedDigit())
            .foregroundStyle(MoMoPalette.muted)

            detailActionBar
        }
    }

    @ViewBuilder
    private var detailActionBar: some View {
        let msgID = effectiveMessageID
        if canResume || effectiveStatus == "blocked" || canStop || (msgID != nil && onJumpToMessage != nil) {
            HStack(spacing: 10) {
                if canResume, let store {
                    Button {
                        retrying = true
                        Task {
                            defer { retrying = false }
                            if await store.retryBackgroundWork(initialWork, fresh: false) {
                                if let onBack { onBack() } else { onDismissSheet() }
                            }
                        }
                    } label: {
                        Text(retrying ? "续跑中…" : "接着上次进度跑")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(MoMoPalette.canvas)
                            .padding(.horizontal, 13)
                            .frame(height: 28)
                            .background(MoMoPalette.ink, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(retrying || !store.canContactServer)
                    .accessibilityIdentifier("activeTasks.detail.resume")

                    Button {
                        retrying = true
                        Task {
                            defer { retrying = false }
                            if await store.retryBackgroundWork(initialWork, fresh: true) {
                                if let onBack { onBack() } else { onDismissSheet() }
                            }
                        }
                    } label: {
                        Text("从头重跑")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(MoMoPalette.muted)
                    }
                    .buttonStyle(.plain)
                    .disabled(retrying || !store.canContactServer)
                    .accessibilityIdentifier("activeTasks.detail.retryFresh")
                } else if effectiveStatus == "blocked", let msgID, let onJumpToMessage {
                    Button {
                        onJumpToMessage(msgID)
                    } label: {
                        Text("去原消息拍板")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(MoMoPalette.canvas)
                            .padding(.horizontal, 13)
                            .frame(height: 28)
                            .background(MoMoPalette.ink, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("activeTasks.detail.jump")
                }

                if effectiveStatus != "blocked", let msgID, let onJumpToMessage {
                    Button {
                        onJumpToMessage(msgID)
                    } label: {
                        Text(canResume ? "回原消息" : "定位原对话")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(MoMoPalette.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("activeTasks.detail.jump")
                }

                if canStop, let store {
                    Button {
                        stopping = true
                        Task {
                            await store.cancelBackgroundWorkByID(
                                initialWork.id,
                                generation: initialWork.executionGeneration ?? 1
                            )
                            await fetchDetail()
                            stopping = false
                        }
                    } label: {
                        Text("停止")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(MoMoPalette.failure)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("activeTasks.detail.stop")
                }
            }
            .padding(.top, 4)
        }
    }

    private var liveStepBanner: some View {
        detailSection(title: "当前步骤") {
            HStack(alignment: .top, spacing: 10) {
                CalmRunningDot()
                    .padding(.top, 5)
                VStack(alignment: .leading, spacing: 4) {
                    Text(currentRunningActivity?.title ?? String(localized: "推进中…"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(MoMoPalette.ink)
                    if let cmd = currentRunningActivity?.detail, !cmd.isEmpty {
                        Text(cmd)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(MoMoPalette.muted)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var dispatchMandateCard: some View {
        detailSection(title: "派发目标") {
            if let scope = detail?.scope, !scope.isEmpty {
                Text(scope)
                    .font(.system(size: 13))
                    .foregroundStyle(MoMoPalette.ink)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let preview = detail?.triggerPreview, !preview.isEmpty {
                Text(preview)
                    .font(.system(size: 12))
                    .foregroundStyle(MoMoPalette.muted)
                    .lineLimit(5)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(MoMoPalette.hoverFill, in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func deliverablesCard(_ attachments: [AgentAttachment]) -> some View {
        detailSection(title: "交付附件（\(attachments.count)）") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(attachments) { item in
                    Button {
                        previewAttachment = item
                    } label: {
                        HStack(spacing: 10) {
                            Text(item.displayFormat)
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(MoMoPalette.ink)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(MoMoPalette.hoverFill, in: RoundedRectangle(cornerRadius: 7))

                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(MoMoPalette.ink)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(item.displaySize)
                                    .font(.system(size: 11))
                                    .foregroundStyle(MoMoPalette.muted)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(MoMoPalette.tertiaryInk)
                        }
                        .padding(10)
                        .background(MoMoPalette.hoverFill, in: RoundedRectangle(cornerRadius: 10))
                        .contentShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("预览附件：\(item.name)")
                    .accessibilityIdentifier("activeTasks.detail.attachment.\(item.id)")
                }
            }
        }
    }

    private func todosCard(_ todos: [ConversationWorkDetail.TodoItem]) -> some View {
        detailSection(title: "检查项") {
            VStack(alignment: .leading, spacing: 7) {
                ForEach(todos) { todo in
                    HStack(alignment: .top, spacing: 8) {
                        Group {
                            switch todo.status {
                            case "completed":
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(MoMoPalette.success)
                            case "in_progress":
                                CalmRunningDot().padding(.top, 3)
                            default:
                                Image(systemName: "circle")
                                    .foregroundStyle(MoMoPalette.muted)
                            }
                        }
                        .font(.system(size: 12.5))
                        .padding(.top, 1)

                        Text(todo.content)
                            .font(.system(size: 12))
                            .foregroundStyle(todo.status == "completed" ? MoMoPalette.muted : MoMoPalette.ink)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private var activitiesCard: some View {
        let activities = detail?.activities ?? []
        let totalSteps = max(detail?.stepCount ?? 0, activities.count)
        let expanded = isActive || isActivitiesExpanded
        return detailSection(title: activities.isEmpty ? "关键脉络" : "关键脉络（\(activities.count)）") {
            if loading && detail == nil {
                Text("加载中…")
                    .font(.system(size: 12))
                    .foregroundStyle(MoMoPalette.muted)
            } else if activities.isEmpty {
                Text(loadError != nil ? "暂时无法读取步骤" : "暂无步骤记录")
                    .font(.system(size: 12))
                    .foregroundStyle(MoMoPalette.muted)
            } else {
                if !isActive {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            isActivitiesExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Text(expanded ? "收起 \(totalSteps) 步" : "展开 \(totalSteps) 步")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(MoMoPalette.muted)
                            Spacer(minLength: 4)
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(MoMoPalette.tertiaryInk)
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("activeTasks.detail.activitiesToggle")
                }
                if expanded {
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(Array(activities.enumerated().reversed()), id: \.element.id) { index, act in
                            activityRow(index: index + 1, item: act)
                        }
                    }
                    .padding(.top, isActive ? 0 : 4)
                }
            }
        }
    }

    private func activityRow(index: Int, item: ConversationWorkDetail.ActivityItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Text(String(format: "%02d", index))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(MoMoPalette.tertiaryInk)
                .frame(width: 20, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(MoMoPalette.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let detailText = item.detail, !detailText.isEmpty {
                    Text(detailText)
                        .font(.system(size: 11, design: item.kind == "tool" ? .monospaced : .default))
                        .foregroundStyle(MoMoPalette.muted)
                        .lineLimit(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func detailSection<Content: View>(
        title: LocalizedStringKey,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Rectangle().fill(MoMoPalette.line).frame(height: 0.5)
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MoMoPalette.tertiaryInk)
                .padding(.top, 4)
            content()
        }
    }
}

private struct ScheduledGroupedCard<Content: View>: View {
    let isPopover: Bool
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .sandInsetStage(cornerRadius: isPopover ? 13 : 15, fill: MoMoPalette.sheetCard)
    }
}

private struct ScheduledTaskItemRow: View {
    let task: ScheduledTask
    let busy: Bool
    let canContactServer: Bool
    let isPopover: Bool
    let onSelect: () -> Void
    let onToggle: (Bool) -> Void
    @State private var hovered = false

    private var trailingMeta: (text: String, tint: Color)? {
        if task.isRunning {
            return (String(localized: "进行中"), MoMoPalette.ink)
        }
        if task.runStatus == .failed {
            return (String(localized: "上次中断"), MoMoPalette.failure)
        }
        if !task.enabled {
            return (String(localized: "已暂停"), MoMoPalette.tertiaryInk)
        }
        if let nextLabel = ScheduledTaskPresentation.nextRunShortLabel(for: task) {
            return (nextLabel, MoMoPalette.tertiaryInk)
        }
        return nil
    }

    private var accessibilityStatus: String {
        if task.isRunning { return String(localized: "进行中") }
        if task.runStatus == .failed { return String(localized: "上次中断") }
        return task.enabled ? String(localized: "已启用") : String(localized: "已暂停")
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onSelect) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(task.title)
                        .font(.system(size: isPopover ? 13.5 : 15, weight: .medium))
                        .foregroundStyle((task.enabled || task.isRunning) ? MoMoPalette.ink : MoMoPalette.muted)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(spacing: 5.5) {
                        Group {
                            if task.isRunning {
                                CalmRunningDot()
                            } else {
                                Circle()
                                    .fill(
                                        task.runStatus == .failed
                                            ? MoMoPalette.failure
                                            : (task.enabled ? MoMoPalette.liveDot : MoMoPalette.tertiaryInk)
                                    )
                                    .frame(width: 6, height: 6)
                            }
                        }
                        .accessibilityHidden(true)

                        Text(task.scheduleLabel)
                            .font(.system(size: isPopover ? 11.5 : 12.5).monospacedDigit())
                            .foregroundStyle(MoMoPalette.muted)
                            .lineLimit(1)

                        if let meta = trailingMeta {
                            Text("·")
                                .font(.system(size: isPopover ? 11.5 : 12.5))
                                .foregroundStyle(MoMoPalette.tertiaryInk)
                            Text(meta.text)
                                .font(.system(size: isPopover ? 11 : 12).monospacedDigit())
                                .foregroundStyle(meta.tint)
                                .lineLimit(1)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(task.title)，\(task.scheduleLabel)，\(accessibilityStatus)")

            if task.canToggle {
                Toggle("", isOn: Binding(
                    get: { task.enabled },
                    set: { newValue in
                        guard newValue != task.enabled else { return }
                        onToggle(newValue)
                    }
                ))
                .labelsHidden()
                .toggleStyle(.momoInkSwitch)
                .disabled(busy || !canContactServer)
                .accessibilityLabel(task.enabled ? "暂停定时任务：\(task.title)" : "启用定时任务：\(task.title)")
                .accessibilityIdentifier("activeTasks.scheduled.toggle.\(task.id)")
            } else {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MoMoPalette.tertiaryInk)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, isPopover ? 10.5 : 13)
        .background(hovered ? MoMoPalette.hoverFill : Color.clear)
        #if os(macOS)
        .onHover { isHovering in
            withAnimation(.easeOut(duration: 0.12)) { hovered = isHovering }
        }
        #endif
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activeTasks.scheduled.item.\(task.id)")
    }
}

private struct FinishedOnceScheduledTaskRow: View {
    let task: ScheduledTask
    let deleting: Bool
    let canContactServer: Bool
    let isPopover: Bool
    let onSelect: () -> Void
    let onRequestDelete: () -> Void
    @State private var hovered = false

    var body: some View {
        let outcome = ScheduledTaskPresentation.finishedOnceOutcome(for: task)
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(outcome.isCompleted ? MoMoPalette.liveDot.opacity(0.14) : MoMoPalette.ink.opacity(0.08))
                Image(systemName: outcome.icon)
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(outcome.isCompleted ? MoMoPalette.liveDot : MoMoPalette.tertiaryInk)
            }
            .frame(width: 18, height: 18)
            .accessibilityHidden(true)

            Button(action: onSelect) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(task.title)
                        .font(.system(size: isPopover ? 13 : 13.5))
                        .foregroundStyle(MoMoPalette.muted)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Text("\(task.scheduleLabel) · \(outcome.label)")
                        .font(.system(size: isPopover ? 11 : 11.5).monospacedDigit())
                        .foregroundStyle(MoMoPalette.tertiaryInk)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(task.title)，\(task.scheduleLabel)，\(outcome.label)")

            Button(action: onRequestDelete) {
                if deleting {
                    ProgressView().controlSize(.mini)
                        .frame(width: 28, height: 22)
                } else {
                    Text("删除")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(MoMoPalette.tertiaryInk)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .disabled(deleting || !canContactServer)
            .accessibilityLabel("删除历史定时：\(task.title)")
            .accessibilityIdentifier("activeTasks.scheduled.delete.\(task.id)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, isPopover ? 9.5 : 11)
        .background(hovered ? MoMoPalette.hoverFill : Color.clear)
        #if os(macOS)
        .onHover { isHovering in
            withAnimation(.easeOut(duration: 0.12)) { hovered = isHovering }
        }
        #endif
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activeTasks.scheduled.item.\(task.id)")
    }
}

private struct ScheduledTaskDetailView: View {
    let store: RemoteTaskStore?
    let task: ScheduledTask
    let isPopover: Bool
    let onPrefillChat: ((String) -> Void)?
    let onOpenLiveTab: () -> Void
    let onBack: () -> Void
    let onDismissSheet: () -> Void

    @State private var toggling = false
    @State private var triggering = false
    @State private var deleting = false
    @State private var confirmDelete = false
    @State private var actionError: String?
    @State private var runFeedback: String?

    private var statusBadge: (text: String, foreground: Color, background: Color) {
        if task.isRunning || triggering {
            return (String(localized: "执行中"), MoMoPalette.ink, MoMoPalette.ink.opacity(0.1))
        }
        if task.runStatus == .failed {
            return (String(localized: "上次中断"), MoMoPalette.failure, MoMoPalette.failureBackground)
        }
        if task.isFinishedOnce {
            let outcome = ScheduledTaskPresentation.finishedOnceOutcome(for: task)
            return outcome.isCompleted
                ? (String(localized: "已结束单次"), MoMoPalette.liveDot, MoMoPalette.liveDot.opacity(0.14))
                : (outcome.label, MoMoPalette.muted, MoMoPalette.ink.opacity(0.06))
        }
        return task.enabled
            ? (String(localized: "已启用"), MoMoPalette.ink, MoMoPalette.ink.opacity(0.1))
            : (String(localized: "已暂停"), MoMoPalette.muted, MoMoPalette.ink.opacity(0.06))
    }

    private var lastRunStatusText: String? {
        guard let st = task.runStatus else { return nil }
        switch st {
        case .running: return String(localized: "正在执行")
        case .completed: return String(localized: "已完成")
        case .skipped: return String(localized: "当日无新记录，已跳过")
        case .cancelled: return String(localized: "已停止")
        case .failed: return String(localized: "执行失败")
        case .unknown: return task.lastRunStatus
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                overviewCard

                promptCard

                if let summary = task.lastRunSummary, !summary.isEmpty {
                    let isFailure = task.runStatus == .failed
                    detailCard(
                        title: isFailure ? "上次执行异常" : "上次执行摘要",
                        icon: isFailure ? "exclamationmark.triangle" : "checkmark.seal",
                        tint: isFailure ? MoMoPalette.failure : MoMoPalette.ink
                    ) {
                        Text(summary)
                            .font(.system(size: 12.5))
                            .foregroundStyle(isFailure ? MoMoPalette.failure : MoMoPalette.ink)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                if let feedback = runFeedback {
                    HStack(spacing: 8) {
                        Text(feedback)
                            .font(.system(size: 12))
                            .foregroundStyle(MoMoPalette.ink)
                        Spacer(minLength: 4)
                        Button("查看动态", action: onOpenLiveTab)
                            .font(.system(size: 12, weight: .semibold))
                            .buttonStyle(.plain)
                            .foregroundStyle(MoMoPalette.ink)
                    }
                    .padding(12)
                    .background(MoMoPalette.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                }

                if let actionError {
                    Text(actionError)
                        .font(.system(size: 12))
                        .foregroundStyle(MoMoPalette.failure)
                        .padding(.horizontal, 4)
                }

                actionButtons
            }
            .padding(16)
        }
        .scrollBounceBehavior(.basedOnSize)
        .phoneScrollHeader {
            VStack(spacing: 0) {
                detailHeaderBar
                Rectangle().fill(MoMoPalette.borderSubtle).frame(height: 0.5)
            }
        }
        .phonePageSurface(background: MoMoPalette.sheetBackdrop)
        .confirmationDialog("删除这条定时任务？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                guard let store else { return }
                deleting = true
                actionError = nil
                Task {
                    defer { deleting = false }
                    do {
                        try await store.deleteScheduledTask(id: task.id)
                        onBack()
                    } catch {
                        actionError = ScheduledTaskPromptBuilder.userFacingError(error)
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            if task.isFinishedOnce {
                Text("删除后将移除历史记录「\(task.title)」，已推送的聊天记录不会受影响。")
            } else {
                Text("删除后将不再按时推送「\(task.title)」，已推送的聊天记录不会受影响。")
            }
        }
    }

    private var detailHeaderBar: some View {
        let badge = statusBadge
        return HStack(spacing: 10) {
            Button(action: onBack) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .semibold))
                    Text("返回")
                        .font(.system(size: 14, weight: .medium))
                }
                .foregroundStyle(MoMoPalette.ink)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("activeTasks.scheduled.detail.back")

            Spacer()

            Text(badge.text)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(badge.foreground)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(badge.background, in: Capsule())

            if !isPopover {
                Button(action: onDismissSheet) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MoMoPalette.muted)
                        .frame(width: 30, height: 30)
                        .background(MoMoPalette.sheetPill, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var overviewCard: some View {
        ScheduledGroupedCard(isPopover: isPopover) {
            VStack(alignment: .leading, spacing: 10) {
                Text(task.title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(MoMoPalette.ink)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 6) {
                    metaRow(label: "触发时间", value: task.scheduleLabel)
                    if task.enabled, let nextTs = task.nextRunAt, nextTs > 0 {
                        metaRow(
                            label: "下次执行",
                            value: AgentTaskDateFormatter.full(Date(timeIntervalSince1970: nextTs))
                        )
                    }
                    if let lastTs = task.lastRunAt, lastTs > 0 {
                        let dateStr = AgentTaskDateFormatter.full(Date(timeIntervalSince1970: lastTs))
                        let value = lastRunStatusText.map { "\(dateStr) · \($0)" } ?? dateStr
                        metaRow(label: "上次执行", value: value)
                    }
                }

                Rectangle()
                    .fill(MoMoPalette.borderSubtle)
                    .frame(height: 0.5)

                if task.canToggle {
                    HStack {
                        Text("自动按时执行")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(MoMoPalette.ink)
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { task.enabled },
                            set: { newValue in
                                guard let store, newValue != task.enabled else { return }
                                toggling = true
                                actionError = nil
                                Task {
                                    defer { toggling = false }
                                    do {
                                        try await store.toggleScheduledTask(task, enabled: newValue)
                                    } catch {
                                        actionError = ScheduledTaskPromptBuilder.userFacingError(error)
                                    }
                                }
                            }
                        ))
                        .labelsHidden()
                        .toggleStyle(.momoInkSwitch)
                        .disabled(toggling || store?.canContactServer != true)
                    }
                } else {
                    nonToggleStatusRow
                }
            }
            .padding(14)
        }
    }

    private var nonToggleStatusRow: some View {
        let note: String
        let icon: String
        let tint: Color
        if task.isRunning || triggering {
            note = String(localized: "任务正在执行中，请稍候")
            icon = "ellipsis.circle"
            tint = MoMoPalette.ink
        } else if task.runStatus == .failed {
            note = String(localized: "单次任务执行中断，可在下方再跑一次")
            icon = "exclamationmark.circle"
            tint = MoMoPalette.failure
        } else {
            let outcome = ScheduledTaskPresentation.finishedOnceOutcome(for: task)
            note = outcome.detailNote
            icon = outcome.isCompleted ? "checkmark" : (outcome.icon == "clock" ? "clock" : "minus.circle")
            tint = outcome.isCompleted ? MoMoPalette.liveDot : MoMoPalette.muted
        }
        return HStack(spacing: 8) {
            Text(note)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(tint)
            Spacer(minLength: 4)
            Image(systemName: icon)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(tint)
        }
    }

    private var promptCard: some View {
        detailCard(title: "任务提示词", icon: "text.alignleft", tint: MoMoPalette.ink) {
            Text(task.prompt)
                .font(.system(size: 13))
                .foregroundStyle(MoMoPalette.ink)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .lineSpacing(3)

            Text("如需修改时间或内容，直接发消息让 MoMo 调整即可。")
                .font(.system(size: 11.5))
                .foregroundStyle(MoMoPalette.muted)
                .padding(.top, 4)
        }
    }

    private var actionButtons: some View {
        VStack(spacing: 10) {
            if let onPrefillChat {
                Button {
                    onPrefillChat(ScheduledTaskPromptBuilder.adjustTaskDraft(for: task))
                } label: {
                    HStack(spacing: 6) {
                        Text("让 MoMo 调整")
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(MoMoPalette.canvas)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .background(MoMoPalette.ink, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("activeTasks.scheduled.detail.editInChat")
            }

            HStack(spacing: 10) {
                Button {
                    guard let store else { return }
                    triggering = true
                    actionError = nil
                    runFeedback = nil
                    Task {
                        defer { triggering = false }
                        do {
                            _ = try await store.runScheduledTaskNow(id: task.id)
                            runFeedback = String(localized: "已开始执行，完成后会直接发到聊天里")
                        } catch {
                            actionError = ScheduledTaskPromptBuilder.userFacingError(error)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        if triggering {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 10.5))
                        }
                        Text(triggering
                             ? String(localized: "触发中…")
                             : (!task.canToggle ? String(localized: "再跑一次") : String(localized: "立即试跑")))
                    }
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(MoMoPalette.ink)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(MoMoPalette.ink.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(triggering || task.isRunning || store?.canContactServer != true)
                .accessibilityIdentifier("activeTasks.scheduled.detail.runNow")

                Button {
                    confirmDelete = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "trash")
                            .font(.system(size: 11.5))
                        Text(deleting ? "删除中…" : "删除")
                    }
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(MoMoPalette.failure)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(MoMoPalette.failure.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(deleting || store?.canContactServer != true)
                .accessibilityIdentifier("activeTasks.scheduled.detail.delete")
            }
        }
    }

    private func metaRow(label: LocalizedStringKey, value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(MoMoPalette.muted)
                .frame(width: 56, alignment: .leading)
            Text(value)
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(MoMoPalette.ink)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func detailCard<Content: View>(
        title: LocalizedStringKey,
        icon: String,
        tint: Color,
        @ViewBuilder content: () -> Content
    ) -> some View {
        ScheduledGroupedCard(isPopover: isPopover) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(tint)
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MoMoPalette.muted)
                    Spacer()
                }
                content()
            }
            .padding(14)
        }
    }
}

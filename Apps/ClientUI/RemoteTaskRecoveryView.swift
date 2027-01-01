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
    struct Item: Identifiable, Equatable {
        let id: String
        let work: ConversationWork
        let title: String
        let statusLabel: String
        let dateBadge: String?
        let summaryPreview: String?
        let isHistorical: Bool
        let isStoppedOrFailed: Bool
    }

    let items: [Item]
    var runningCount: Int { items.count }
    var count: Int { runningCount }
    var hasAttention: Bool { false }
    var badgeText: String? {
        guard count > 0 else { return nil }
        return count > 9 ? "9+" : "\(count)"
    }

    var tooltipText: String {
        if runningCount > 0 {
            return String(localized: "\(runningCount) 项进行中")
        }
        return String(localized: "任务")
    }

    @MainActor
    static func makeItem(from work: ConversationWork, store: RemoteTaskStore?, isRecent: Bool) -> Item {
        let parent = store?.sharedRuns.first {
            (work.workID != nil && $0.workID == work.workID) || $0.runID == work.originRunID
        }
        let rawTitle = (work.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackTitle = (parent?.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = !rawTitle.isEmpty ? rawTitle : (!fallbackTitle.isEmpty ? fallbackTitle : String(localized: "后台任务"))

        let terminalStates: Set<String> = ["completed", "dropped", "failed", "interrupted", "incomplete", "cancelled", "blocked", "unknown"]
        let stoppedStates: Set<String> = ["cancelled", "failed", "interrupted", "incomplete", "blocked"]
        let terminalWork = isRecent || terminalStates.contains(work.state)
        let stopping = (store?.isControlInFlight(work.id) == true) || (work.cancelRequested == true && !terminalWork)
        let stoppedOrFailed = stoppedStates.contains(work.state)
        let isWaitingExternal = !isRecent && (
            work.waitReason == "external"
            || work.nativeState == "idle"
            || work.nativeState == "proactive:idle"
        )
        let statusLabel: String
        if stopping {
            statusLabel = String(localized: "正在停止")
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
                statusLabel = String(localized: "已暂停")
            default:
                statusLabel = String(localized: "已完成")
            }
        } else if work.waitReason == "computer_human" {
            statusLabel = String(localized: "等待交还电脑")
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
        let dateBadge: String?
        if let recTs = work.sourceRecordedAt, recTs > 0 {
            let recDate = Date(timeIntervalSince1970: recTs)
            dateBadge = !cal.isDate(recDate, inSameDayAs: refDate)
                ? String(localized: "源录音 \(AgentTaskDateFormatter.monthDay(recDate))")
                : AgentTaskDateFormatter.shortTimestamp(refDate)
        } else if let ts = work.updatedAt ?? work.createdAt, ts > 0 {
            dateBadge = AgentTaskDateFormatter.shortTimestamp(Date(timeIntervalSince1970: ts))
        } else {
            dateBadge = nil
        }

        let cleanSummary = OrcaTimelineBuilder.stripChoiceBlocks(work.summary ?? "")
        return Item(
            id: "work:\(work.id)",
            work: work,
            title: resolvedTitle,
            statusLabel: statusLabel,
            dateBadge: dateBadge,
            summaryPreview: cleanSummary.isEmpty ? nil : cleanSummary,
            isHistorical: isRecent,
            isStoppedOrFailed: stoppedOrFailed
        )
    }

    @MainActor
    init(store: RemoteTaskStore?) {
        guard let store else {
            self.items = []
            return
        }
        let activeWorks = store.backgroundWork.filter { work in
            work.isPending && !(work.state == "cancelled" && work.reportState == "cancelled")
        }
        self.items = activeWorks.map { Self.makeItem(from: $0, store: store, isRecent: false) }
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

    /// Maps transport and HTTP failures to calm, user-facing messages (never raw `NSURLErrorDomain` text).
    static func userFacingError(
        _ error: Error,
        notFoundMessage: String = String(localized: "这条定时任务已不存在"),
        fallbackMessage: String = String(localized: "操作未完成，请稍后重试")
    ) -> String {
        if AgentTransportFailure.isSocketOrLinkFailure(error) {
            return String(localized: "暂时无法连接 Mac，请稍后重试")
        }
        if case AgentClientError.http(let status, _, _, _) = error {
            switch status {
            case 401, 403: return String(localized: "配对已失效，请重新连接")
            case 404: return notFoundMessage
            case 408: return String(localized: "请求超时，请稍后重试")
            case 409: return String(localized: "任务正在执行中，请稍候")
            case 500...: return String(localized: "Mac 服务暂时繁忙，请稍后重试")
            default: return fallbackMessage
            }
        }
        return fallbackMessage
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
    #if os(iOS)
    private static let sheetHeaderMetrics: (top: CGFloat, titleSize: CGFloat, tracking: CGFloat) = (20, 17, -0.24)
    #else
    private static let sheetHeaderMetrics: (top: CGFloat, titleSize: CGFloat, tracking: CGFloat) = (14, 15.5, -0.18)
    #endif

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var segmentNamespace
    @ScaledMetric(relativeTo: .headline) private var sheetTitleSize: CGFloat = sheetHeaderMetrics.titleSize
    @ScaledMetric(relativeTo: .body) private var sheetBubbleSize: CGFloat = 14.5
    @State private var activeTab: PanelTab = .live
    @State private var selectedWork: ConversationWork?
    @State private var selectedScheduledTaskID: String?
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
    @State private var pendingStopItem: AgentActiveTasksSnapshot.Item?
    @State private var lastDismissedItem: AgentActiveTasksSnapshot.Item?
    @State private var undoToastTask: Task<Void, Never>?
    @State private var inFlightDismissTasks: [String: Task<Bool, Never>] = [:]
    @State private var liveActionError: String?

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
            }
            return AgentActiveTasksSnapshot.makeItem(from: merged, store: store, isRecent: false)
        }
    }

    private var recentItems: [AgentActiveTasksSnapshot.Item] {
        let activeIDs = Set(activeItems.map { $0.work.id })
        return (store?.workOverview?.recent ?? [])
            .filter { !activeIDs.contains($0.id) && !$0.id.hasPrefix("choice:") && $0.state != "dropped" }
            .map { AgentActiveTasksSnapshot.makeItem(from: $0, store: store, isRecent: true) }
    }

    private var inProgressItems: [AgentActiveTasksSnapshot.Item] {
        let cal = Calendar.current
        let todayStopped = recentItems.filter { item in
            guard item.isStoppedOrFailed else { return false }
            guard let ts = item.work.updatedAt ?? item.work.createdAt, ts > 0 else { return true }
            return cal.isDateInToday(Date(timeIntervalSince1970: ts))
        }
        return activeItems + todayStopped
    }

    private var todayDoneItems: [AgentActiveTasksSnapshot.Item] {
        let cal = Calendar.current
        return recentItems.filter { item in
            guard !item.isStoppedOrFailed else { return false }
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
            guard !activeIDs.contains(work.id), !work.id.hasPrefix("choice:"), seen.insert(work.id).inserted else { continue }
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
        activeItems.count
    }

    private var topScrollFadeHeight: CGFloat {
        #if os(iOS)
        if #available(iOS 26, *) { return 0 }
        #endif
        return 12
    }

    private var headerControlHeight: CGFloat {
        isPopover ? 30 : 34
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
                .id(work.id)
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
            if isDetail { clearUndoToast(); pendingStopItem = nil }
            onDetailPresentedChange?(isDetail)
        }
        .onChange(of: activeTab) { _, tab in
            if tab != .live { clearUndoToast(); pendingStopItem = nil }
        }
        .onDisappear {
            clearUndoToast()
            pendingStopItem = nil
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
        .momoScrollEdgeFade(
            top: topScrollFadeHeight,
            surface: MoMoPalette.sheetBackdrop
        )
        .phoneScrollHeader {
            headerBar
        }
        .overlay(alignment: .bottom) {
            if activeTab == .live, let dismissed = lastDismissedItem {
                undoToastView(for: dismissed)
                    .padding(.horizontal, isPopover ? 12 : 16)
                    .padding(.bottom, isPopover ? 12 : 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.06), value: lastDismissedItem?.id)
        .confirmationDialog(
            stopConfirmTitle(for: pendingStopItem),
            isPresented: Binding(
                get: { pendingStopItem != nil },
                set: { if !$0 { pendingStopItem = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingStopItem
        ) { target in
            Button("停止任务", role: .destructive) {
                confirmStopLiveItem(target)
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            #if os(iOS)
            Text("停止后任务会暂停在当前进度，仍可发消息继续或左滑清理。")
            #else
            Text("停止后任务会暂停在当前进度，仍可发消息继续或右键清理。")
            #endif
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
        let inProgress = self.inProgressItems
        let todayDone = self.todayDoneItems
        let earlierDone = self.earlierDoneItems
        let skipped = self.skippedItems

        if inProgress.isEmpty && todayDone.isEmpty && earlierDone.isEmpty && skipped.isEmpty {
            emptyState
        } else {
            #if os(iOS)
            liveTabListIOS(
                inProgress: inProgress,
                todayDone: todayDone,
                earlierDone: earlierDone,
                skipped: skipped
            )
            #else
            liveTabScrollMacOS(
                inProgress: inProgress,
                todayDone: todayDone,
                earlierDone: earlierDone,
                skipped: skipped
            )
            #endif
        }
    }

    #if os(iOS)
    private func liveTabListIOS(
        inProgress: [AgentActiveTasksSnapshot.Item],
        todayDone: [AgentActiveTasksSnapshot.Item],
        earlierDone: [AgentActiveTasksSnapshot.Item],
        skipped: [AgentActiveTasksSnapshot.Item]
    ) -> some View {
        List {
            if let err = liveActionError, !err.isEmpty {
                Section {
                    liveErrorBanner(err)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }

            if !inProgress.isEmpty {
                Section {
                    ForEach(inProgress) { item in
                        liveRowIOS(item)
                    }
                } header: {
                    liveSectionHeader(title: "进行中", count: inProgress.count, isFirst: true, inList: true)
                        .textCase(nil)
                        .listRowInsets(EdgeInsets())
                }
            }

            if !todayDone.isEmpty {
                Section {
                    ForEach(todayDone) { item in
                        liveRowIOS(item)
                    }
                } header: {
                    liveSectionHeader(title: "今天已完成", count: todayDone.count, isFirst: inProgress.isEmpty, inList: true)
                        .textCase(nil)
                        .listRowInsets(EdgeInsets())
                }
            }

            if !earlierDone.isEmpty {
                Section {
                    if isEarlierExpanded {
                        ForEach(earlierDone) { item in
                            liveRowIOS(item)
                        }
                    }
                } header: {
                    quietDisclosureHeader(
                        title: "更早 · \(earlierDone.count) 项",
                        isExpanded: $isEarlierExpanded,
                        id: "activeTasks.earlier",
                        inList: true
                    )
                    .textCase(nil)
                    .listRowInsets(EdgeInsets())
                }
            }

            if !skipped.isEmpty {
                Section {
                    if isSkippedExpanded {
                        ForEach(skipped) { item in
                            iosStyledRow(for: item) { skippedRow(item) }
                        }
                    }
                } header: {
                    quietDisclosureHeader(
                        title: "核查跳过 · \(skipped.count)",
                        isExpanded: $isSkippedExpanded,
                        id: "activeTasks.skippedCategory",
                        inList: true
                    )
                    .textCase(nil)
                    .listRowInsets(EdgeInsets())
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(MoMoPalette.sheetBackdrop)
        .listSectionSpacing(4)
        .contentMargins(.horizontal, 14, for: .scrollContent)
        .contentMargins(.top, 0, for: .scrollContent)
        .contentMargins(.bottom, lastDismissedItem != nil ? 76 : 24, for: .scrollContent)
        .environment(\.defaultMinListRowHeight, 10)
        .scrollBounceBehavior(.basedOnSize)
    }

    private func liveRowIOS(_ item: AgentActiveTasksSnapshot.Item) -> some View {
        iosStyledRow(for: item) {
            LiveTaskCardRow(
                item: item,
                isPopover: isPopover,
                onSelect: { selectedWork = item.work }
            )
        }
    }

    private func iosStyledRow<Content: View>(
        for item: AgentActiveTasksSnapshot.Item,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .listRowInsets(EdgeInsets())
            .listRowBackground(MoMoPalette.sheetCard)
            .listRowSeparatorTint(MoMoPalette.borderSubtle)
            .alignmentGuide(.listRowSeparatorLeading) { _ in 14 }
            .alignmentGuide(.listRowSeparatorTrailing) { d in d.width - 14 }
            .modifier(liveRowActionsModifier(for: item))
    }
    #endif

    #if !os(iOS)
    private func liveTabScrollMacOS(
        inProgress: [AgentActiveTasksSnapshot.Item],
        todayDone: [AgentActiveTasksSnapshot.Item],
        earlierDone: [AgentActiveTasksSnapshot.Item],
        skipped: [AgentActiveTasksSnapshot.Item]
    ) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let err = liveActionError, !err.isEmpty {
                    liveErrorBanner(err)
                        .padding(.horizontal, isPopover ? 12 : 14)
                        .padding(.top, 10)
                }

                if !inProgress.isEmpty {
                    liveSectionHeader(title: "进行中", count: inProgress.count, isFirst: true)
                    macGroupedCard(items: inProgress) { item in
                        LiveTaskCardRow(item: item, isPopover: isPopover, onSelect: { selectedWork = item.work })
                    }
                }

                if !todayDone.isEmpty {
                    liveSectionHeader(title: "今天已完成", count: todayDone.count, isFirst: inProgress.isEmpty)
                    macGroupedCard(items: todayDone) { item in
                        LiveTaskCardRow(item: item, isPopover: isPopover, onSelect: { selectedWork = item.work })
                    }
                }

                if !earlierDone.isEmpty {
                    quietDisclosureHeader(
                        title: "更早 · \(earlierDone.count) 项",
                        isExpanded: $isEarlierExpanded,
                        id: "activeTasks.earlier"
                    )
                    if isEarlierExpanded {
                        macGroupedCard(items: earlierDone) { item in
                            LiveTaskCardRow(item: item, isPopover: isPopover, onSelect: { selectedWork = item.work })
                        }
                        .transition(.opacity)
                    }
                }

                if !skipped.isEmpty {
                    quietDisclosureHeader(
                        title: "核查跳过 · \(skipped.count)",
                        isExpanded: $isSkippedExpanded,
                        id: "activeTasks.skippedCategory"
                    )
                    if isSkippedExpanded {
                        macGroupedCard(items: skipped) { item in
                            skippedRow(item)
                        }
                        .transition(.opacity)
                    }
                }
            }
            .padding(.bottom, lastDismissedItem != nil ? 64 : 18)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func macGroupedCard<Row: View>(
        items: [AgentActiveTasksSnapshot.Item],
        @ViewBuilder row: @escaping (AgentActiveTasksSnapshot.Item) -> Row
    ) -> some View {
        ScheduledGroupedCard(isPopover: isPopover) {
            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                if idx > 0 { cardDivider }
                row(item).modifier(liveRowActionsModifier(for: item))
            }
        }
        .padding(.horizontal, isPopover ? 12 : 14)
    }
    #endif

    private func skippedRow(_ item: AgentActiveTasksSnapshot.Item) -> some View {
        Button {
            selectedWork = item.work
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(item.summaryPreview.map { "\(item.title) · \($0)" } ?? item.title)
                    .font(.system(size: isPopover ? 12 : 12.5))
                    .foregroundStyle(MoMoPalette.muted)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let time = item.dateBadge {
                    Text(time)
                        .font(.system(size: isPopover ? 11 : 11.5).monospacedDigit())
                        .foregroundStyle(MoMoPalette.tertiaryInk)
                }
            }
            .padding(.horizontal, isPopover ? 13 : 14)
            .padding(.vertical, isPopover ? 8.5 : 9.5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("activeTasks.item.\(item.id)")
    }

    private func liveRowActionsModifier(for item: AgentActiveTasksSnapshot.Item) -> LiveRowActionsModifier {
        LiveRowActionsModifier(
            isHistorical: item.isHistorical,
            canStop: !item.isHistorical && item.work.cancellable != false,
            onRequestStop: { pendingStopItem = item },
            onDismiss: { dismissLiveItem(item) }
        )
    }

    private func liveErrorBanner(_ err: String) -> some View {
        HStack(spacing: 8) {
            Text(err)
                .font(.system(size: 12))
                .foregroundStyle(MoMoPalette.failure)
            Spacer(minLength: 4)
            Button("知道了") { liveActionError = nil }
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
    }

    private func undoToastView(for item: AgentActiveTasksSnapshot.Item) -> some View {
        HStack(spacing: 12) {
            Text("已清理「\(Self.abbreviatedTitle(item.title, maxChars: 13))」")
                .font(.system(size: 13))
                .foregroundStyle(MoMoPalette.toastInk)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Button {
                restoreDismissedItem(item)
            } label: {
                Text("撤销")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.14), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("activeTasks.undoDismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(MoMoPalette.toastSurface)
                .shadow(color: Color.black.opacity(0.22), radius: 12, x: 0, y: 6)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activeTasks.undoToast")
    }

    private static func abbreviatedTitle(_ raw: String, maxChars: Int) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxChars else { return trimmed }
        return String(trimmed.prefix(maxChars)) + "…"
    }

    private func stopConfirmTitle(for item: AgentActiveTasksSnapshot.Item?) -> String {
        guard let item else { return String(localized: "停止这项任务？") }
        return String(localized: "停止「\(Self.abbreviatedTitle(item.title, maxChars: 18))」？")
    }

    private func clearUndoToast() {
        undoToastTask?.cancel()
        undoToastTask = nil
        lastDismissedItem = nil
    }

    private func showUndoToast(for item: AgentActiveTasksSnapshot.Item) {
        undoToastTask?.cancel()
        lastDismissedItem = item
        let tokenID = item.id
        undoToastTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(4500)) } catch { return }
            if lastDismissedItem?.id == tokenID {
                lastDismissedItem = nil
            }
        }
    }

    private func dismissLiveItem(_ item: AgentActiveTasksSnapshot.Item) {
        guard let store else { return }
        liveActionError = nil
        if selectedWork?.id == item.work.id {
            selectedWork = nil
        }
        showUndoToast(for: item)
        let workID = item.work.id
        let task = Task<Bool, Never> { @MainActor in
            defer { inFlightDismissTasks.removeValue(forKey: workID) }
            do {
                try await store.dismissWork(item.work)
                return true
            } catch {
                if lastDismissedItem?.id == item.id {
                    clearUndoToast()
                }
                liveActionError = ScheduledTaskPromptBuilder.userFacingError(
                    error,
                    notFoundMessage: String(localized: "这条任务已不存在"),
                    fallbackMessage: String(localized: "清理未完成，请稍后重试")
                )
                return false
            }
        }
        inFlightDismissTasks[workID] = task
    }

    private func restoreDismissedItem(_ item: AgentActiveTasksSnapshot.Item) {
        guard let store else { return }
        clearUndoToast()
        liveActionError = nil
        let pendingDismiss = inFlightDismissTasks[item.work.id]
        Task { @MainActor in
            if let pendingDismiss {
                let dismissed = await pendingDismiss.value
                guard dismissed else { return }
            }
            do {
                try await store.restoreWork(item.work)
            } catch {
                liveActionError = ScheduledTaskPromptBuilder.userFacingError(
                    error,
                    notFoundMessage: String(localized: "这条任务已不存在"),
                    fallbackMessage: String(localized: "撤销未完成，请稍后重试")
                )
            }
        }
    }

    private func confirmStopLiveItem(_ item: AgentActiveTasksSnapshot.Item) {
        guard let store else { return }
        liveActionError = nil
        let targetID = item.work.id
        let gen = item.work.executionGeneration ?? 1
        Task {
            let err = await store.cancelBackgroundWorkByID(targetID, generation: gen)
            if let err, !err.isEmpty {
                liveActionError = err
            }
            _ = try? await store.refreshWorkOverview()
        }
    }

    private var cardDivider: some View {
        Rectangle()
            .fill(MoMoPalette.borderSubtle)
            .frame(height: 0.5)
            .padding(.horizontal, isPopover ? 13 : 14)
    }

    private func liveSectionHeader(title: LocalizedStringKey, count: Int, isFirst: Bool, inList: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: isPopover ? 11.5 : 12, weight: .semibold))
                .foregroundStyle(MoMoPalette.tertiaryInk)
            Spacer(minLength: 8)
            Text("\(count)")
                .font(.system(size: isPopover ? 11.5 : 12, weight: .medium).monospacedDigit())
                .foregroundStyle(MoMoPalette.tertiaryInk)
        }
        .padding(.horizontal, inList ? 6 : (isPopover ? 18 : 20))
        .padding(.top, isFirst ? 10 : 12)
        .padding(.bottom, 7)
    }

    private func quietDisclosureHeader(title: LocalizedStringKey, isExpanded: Binding<Bool>, id: String, inList: Bool = false) -> some View {
        Button {
            withAnimation(.easeOut(duration: 0.16)) {
                isExpanded.wrappedValue.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: isPopover ? 12 : 12.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(MoMoPalette.tertiaryInk)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(MoMoPalette.tertiaryInk)
                    .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
            }
            .padding(.horizontal, inList ? 6 : (isPopover ? 18 : 20))
            .padding(.top, 12)
            .padding(.bottom, 8)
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
                        .padding(.top, 12)
                        .padding(.bottom, 7)

                        ScheduledGroupedCard(isPopover: isPopover) {
                            ForEach(Array(activeTasks.enumerated()), id: \.element.id) { idx, task in
                                if idx > 0 { cardDivider }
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
                        quietDisclosureHeader(
                            title: "已结束单次 · \(finishedOnce.count)",
                            isExpanded: $isFinishedOnceExpanded,
                            id: "activeTasks.scheduled.finishedOnceToggle"
                        )

                        if isFinishedOnceExpanded {
                            ScheduledGroupedCard(isPopover: isPopover) {
                                ForEach(Array(finishedOnce.enumerated()), id: \.element.id) { idx, task in
                                    if idx > 0 { cardDivider }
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

    private var headerBar: some View {
        let enabledScheduledCount = activeScheduledTasks.filter(\.enabled).count
        return HStack(spacing: 8) {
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
            .background {
                activeSegmentThumb
                    .matchedGeometryEffect(id: activeTab, in: segmentNamespace, isSource: false)
            }
            .padding(.horizontal, 3)
            .frame(height: headerControlHeight)
            .background(MoMoPalette.sheetPill, in: Capsule())

            Spacer(minLength: 8)

            if activeTab == .scheduled, let onPrefillChat {
                Button {
                    onPrefillChat(ScheduledTaskPromptBuilder.newTaskDraft())
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: isPopover ? 11 : 11.5, weight: .semibold))
                        Text("新建")
                            .font(.system(size: isPopover ? 12 : 12.5, weight: .medium))
                    }
                    .foregroundStyle(MoMoPalette.ink)
                    .padding(.horizontal, isPopover ? 10 : 12)
                    .frame(height: headerControlHeight)
                    .background(MoMoPalette.sheetPill, in: Capsule())
                    .contentShape(Capsule().inset(by: isPopover ? 0 : -4))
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
                        .frame(width: headerControlHeight, height: headerControlHeight)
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
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MoMoPalette.ink.opacity(0.70))
                        .frame(width: headerControlHeight, height: headerControlHeight)
                        .background(MoMoPalette.sheetPill, in: Circle())
                        .contentShape(Circle().inset(by: -4))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
                .accessibilityIdentifier("activeTasks.close")
            }
        }
        .padding(.horizontal, isPopover ? 14 : 16)
        .padding(.top, isPopover ? 10 : 18)
        .padding(.bottom, 8)
    }

    private var activeSegmentThumb: some View {
        let isDark = colorScheme == .dark
        return Capsule()
            .fill(MoMoPalette.sheetSegmentActive)
            .shadow(
                color: isDark ? Color.black.opacity(0.25) : Color.black.opacity(0.08),
                radius: isDark ? 1.5 : 2.5,
                x: 0,
                y: 1
            )
            .overlay {
                Capsule()
                    .strokeBorder(
                        isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.03),
                        lineWidth: 0.5
                    )
            }
            .padding(.vertical, 3)
            .allowsHitTesting(false)
    }

    private func segmentTab(tab: PanelTab, title: LocalizedStringKey, badge: String?, id: String) -> some View {
        let selected = activeTab == tab
        return Button {
            withAnimation(reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.08)) {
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
            .padding(.horizontal, isPopover ? 10 : 13)
            .frame(height: headerControlHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(id)
        .matchedGeometryEffect(id: tab, in: segmentNamespace, isSource: true)
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            if let err = liveActionError, !err.isEmpty {
                liveErrorBanner(err)
                    .padding(.horizontal, isPopover ? 12 : 14)
                    .padding(.top, 10)
            }
            Spacer(minLength: 0)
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
            .padding(28)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("activeTasks.empty")
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct LiveRowActionsModifier: ViewModifier {
    let isHistorical: Bool
    let canStop: Bool
    let onRequestStop: () -> Void
    let onDismiss: () -> Void

    func body(content: Content) -> some View {
        content
            #if os(iOS)
            .swipeActions(edge: .trailing, allowsFullSwipe: isHistorical) {
                if isHistorical {
                    Button(action: onDismiss) {
                        Label("删除", systemImage: "trash")
                    }
                    .tint(MoMoPalette.destructiveAction)
                } else if canStop {
                    Button(action: onRequestStop) {
                        Label("停止", systemImage: "stop.fill")
                    }
                    .tint(MoMoPalette.stopAction)
                }
            }
            #endif
            .contextMenu {
                if isHistorical {
                    Button(role: .destructive, action: onDismiss) {
                        Label("删除", systemImage: "trash")
                    }
                } else if canStop {
                    Button(role: .destructive, action: onRequestStop) {
                        Label("停止任务", systemImage: "stop.fill")
                    }
                }
            }
    }
}

private struct LiveTaskCardRow: View {
    let item: AgentActiveTasksSnapshot.Item
    let isPopover: Bool
    let onSelect: () -> Void
    @State private var hovered = false

    private var subtitleText: String {
        if item.isStoppedOrFailed {
            if let summary = item.summaryPreview, !summary.isEmpty, summary != "已停止" {
                return summary
            }
            return item.work.state == "cancelled"
                ? String(localized: "已停止 · 发消息就能继续")
                : "\(item.statusLabel) · " + String(localized: "发消息就能继续")
        }
        return item.summaryPreview ?? item.statusLabel
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(alignment: .top, spacing: 11) {
                Group {
                    if !item.isHistorical {
                        CalmRunningDot()
                            .padding(.top, isPopover ? 6 : 7)
                    } else if item.isStoppedOrFailed {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(MoMoPalette.failure)
                            .frame(width: 7, height: 7)
                            .padding(.top, isPopover ? 6 : 7)
                    } else {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(MoMoPalette.tertiaryInk)
                            .padding(.top, isPopover ? 4.5 : 5.5)
                    }
                }
                .frame(width: 16, alignment: .center)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.system(size: isPopover ? 13.5 : 15, weight: .medium))
                        .foregroundStyle(MoMoPalette.ink)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(subtitleText)
                        .font(.system(size: isPopover ? 12 : 13))
                        .foregroundStyle(MoMoPalette.muted)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                HStack(spacing: 5) {
                    if let time = item.dateBadge {
                        Text(time)
                            .font(.system(size: isPopover ? 11.5 : 12).monospacedDigit())
                            .foregroundStyle(MoMoPalette.tertiaryInk)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MoMoPalette.tertiaryInk.opacity(0.75))
                }
                .padding(.top, 2)
            }
            .padding(.horizontal, isPopover ? 13 : 14)
            .padding(.vertical, isPopover ? 10.5 : 12.5)
            .background(hovered ? MoMoPalette.hoverFill : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(item.title)，\(item.statusLabel)")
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
    let work: ConversationWork
    var id: String { work.id }

    @MainActor
    static func resolve(_ workID: String, in store: RemoteTaskStore?) -> PresentedWorkDetail {
        let resolved = store?.resolveCachedWork(id: workID)
            ?? ConversationWork(id: workID, state: "completed", reportState: "reported")
        return PresentedWorkDetail(work: resolved)
    }
}

enum AgentTaskDetailLoadState: Equatable {
    case idle
    case loading
    case failed(String)
}

private extension OrcaToolIcon {
    var sfSymbolName: String {
        switch self {
        case .eye: "eye"
        case .search: "magnifyingglass"
        case .terminal: "terminal"
        case .pencil: "pencil"
        case .globe: "globe"
        case .bot: "cpu"
        case .brain: "brain"
        }
    }
}

private struct OrcaShimmerText: View {
    let text: String
    let font: Font
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sweepPhase: CGFloat = -0.8

    var body: some View {
        let base = Text(text).font(font)
        if reduceMotion {
            base.foregroundStyle(MoMoPalette.muted)
        } else {
            base
                .foregroundStyle(MoMoPalette.ink.opacity(0.46))
                .overlay {
                    GeometryReader { geo in
                        let width = max(geo.size.width, 60)
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: MoMoPalette.ink.opacity(0.95), location: 0.5),
                                .init(color: .clear, location: 1.0),
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: width * 0.55)
                        .offset(x: sweepPhase * width)
                        .onAppear {
                            sweepPhase = -0.6
                            withAnimation(.linear(duration: 2.1).repeatForever(autoreverses: false)) {
                                sweepPhase = 1.15
                            }
                        }
                    }
                    .mask(base)
                    .allowsHitTesting(false)
                }
        }
    }
}

private struct OrcaElapsedClock: View {
    let startedAt: Double?
    @State private var fallbackAnchor = Date().timeIntervalSince1970

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let anchor = startedAt ?? fallbackAnchor
            let elapsed = max(1, Int(context.date.timeIntervalSince1970 - anchor))
            Text("\(elapsed)s")
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(MoMoPalette.tertiaryInk)
        }
    }
}

private struct OrcaReasoningRow: View {
    let block: OrcaReasoningBlock
    let isOpen: Bool
    let onToggle: () -> Void
    @State private var hovered = false

    private var labelText: String {
        if block.isLive {
            return String(localized: "正在思考")
        }
        if let sec = block.durationSeconds, sec > 0 {
            return String(localized: "已思考 \(sec) 秒")
        }
        return String(localized: "思考过程")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button(action: onToggle) {
                HStack(spacing: 6) {
                    Image(systemName: OrcaToolIcon.brain.sfSymbolName)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(MoMoPalette.ink.opacity(0.50))
                        .frame(width: 14, height: 14)

                    if block.isLive {
                        OrcaShimmerText(text: labelText, font: .system(size: 13))
                        OrcaElapsedClock(startedAt: block.startedAt)
                    } else {
                        Text(labelText)
                            .font(.system(size: 13))
                            .foregroundStyle(hovered ? MoMoPalette.ink.opacity(0.84) : MoMoPalette.ink.opacity(0.52))
                    }

                    if !block.body.isEmpty {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(MoMoPalette.tertiaryInk)
                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 2)
                .padding(.horizontal, 4)
                .background(hovered ? MoMoPalette.hoverFill : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(block.body.isEmpty)
            #if os(macOS)
            .onHover { hovered = $0 }
            #endif

            if isOpen && !block.body.isEmpty {
                Text(block.body)
                    .font(.system(size: 12.5))
                    .lineSpacing(3)
                    .foregroundStyle(MoMoPalette.ink.opacity(0.52))
                    .textSelection(.enabled)
                    .padding(.leading, 20)
                    .padding(.bottom, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.leading, -4)
    }
}

private struct OrcaToolLineRow: View {
    let step: OrcaToolStep
    let isOpen: Bool
    let onToggle: () -> Void
    @State private var hovered = false

    private var isErrorOrInterrupted: Bool {
        step.state == .interrupted || step.state == .failed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                guard step.hasDetail else { return }
                onToggle()
            } label: {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: isErrorOrInterrupted ? "xmark" : step.icon.sfSymbolName)
                        .font(.system(size: isErrorOrInterrupted ? 11 : 12, weight: isErrorOrInterrupted ? .semibold : .regular))
                        .foregroundStyle(isErrorOrInterrupted ? MoMoPalette.failure : MoMoPalette.ink.opacity(0.50))
                        .frame(width: 14, height: 18)

                    if step.state == .running {
                        OrcaShimmerText(
                            text: String(localized: "正在\(step.verb) \(step.target)"),
                            font: .system(size: 13)
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        let targetText = step.state == .interrupted && !step.target.contains("已中断")
                            ? "\(step.target)（" + String(localized: "已中断") + "）"
                            : step.target
                        (
                            Text(step.verb)
                                .font(.system(size: 13))
                                .foregroundColor(hovered ? MoMoPalette.muted : MoMoPalette.ink.opacity(0.50))
                            + Text(" ")
                            + Text(targetText)
                                .font(step.targetMono ? .system(size: 12, design: .monospaced) : .system(size: 13))
                                .foregroundColor(
                                    isErrorOrInterrupted
                                        ? MoMoPalette.tertiaryInk
                                        : (hovered ? MoMoPalette.ink : MoMoPalette.ink.opacity(0.84))
                                )
                            + (step.meta.map {
                                Text(" \($0)")
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundColor(MoMoPalette.tertiaryInk)
                            } ?? Text(""))
                        )
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if step.hasDetail {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(MoMoPalette.tertiaryInk)
                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                            .frame(width: 14, height: 18)
                    }
                }
                .padding(.vertical, 2.5)
                .padding(.horizontal, 4)
                .background(hovered && step.hasDetail ? MoMoPalette.hoverFill : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!step.hasDetail)
            #if os(macOS)
            .onHover { hovered = $0 }
            #endif

            if isOpen && step.hasDetail {
                VStack(alignment: .leading, spacing: 5) {
                    if let cmd = step.command, !cmd.isEmpty {
                        orcaCodeBox(text: "$ \(cmd)", isProse: false, isCommand: true)
                    }
                    if let out = step.output, !out.isEmpty {
                        orcaCodeBox(text: out, isProse: step.outputIsProse, isCommand: false)
                    }
                }
                .padding(.leading, 20)
                .padding(.bottom, 4)
            }
        }
        .padding(.leading, -4)
    }

    private func orcaCodeBox(text: String, isProse: Bool, isCommand: Bool) -> some View {
        ScrollView {
            Text(text)
                .font(isProse ? .system(size: 12) : .system(size: 11.5, design: .monospaced))
                .lineSpacing(2.5)
                .foregroundStyle(isCommand || isProse ? MoMoPalette.muted : MoMoPalette.ink.opacity(0.84))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.vertical, isCommand ? 5.5 : 7)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: isCommand ? 76 : 164)
        .background(MoMoPalette.codeSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(MoMoPalette.borderDefault, lineWidth: 0.5)
        }
    }
}

private struct OrcaToolRunRow: View {
    let run: OrcaToolRun
    let isStopped: Bool
    let isOpen: Bool
    let openStepIDs: Set<String>
    let onToggleRun: () -> Void
    let onToggleStep: (String) -> Void
    @State private var hovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(action: onToggleRun) {
                HStack(alignment: .top, spacing: 6) {
                    headGlyph
                    headTitle
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(MoMoPalette.tertiaryInk)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .frame(width: 14, height: 20)
                }
                .padding(.vertical, 2)
                .padding(.horizontal, 4)
                .background(hovered ? MoMoPalette.hoverFill : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            #if os(macOS)
            .onHover { hovered = $0 }
            #endif

            if isOpen {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(run.steps) { step in
                        OrcaToolLineRow(
                            step: step,
                            isOpen: openStepIDs.contains(step.id),
                            onToggle: { onToggleStep(step.id) }
                        )
                    }
                }
                .padding(.leading, 13)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(MoMoPalette.line)
                        .frame(width: 1)
                }
                .padding(.leading, 6)
                .padding(.vertical, 2)
            }
        }
        .padding(.leading, -4)
    }

    @ViewBuilder
    private var headGlyph: some View {
        let showErr = !run.isLive && (isStopped || run.hasInterruptedStep)
        let activeIcon = run.activeStep?.icon ?? run.icon
        Image(systemName: showErr ? "xmark" : activeIcon.sfSymbolName)
            .font(.system(size: showErr ? 11 : 12.5, weight: showErr ? .semibold : .regular))
            .foregroundStyle(showErr ? MoMoPalette.failure : MoMoPalette.ink.opacity(0.50))
            .frame(width: 14, height: 20)
    }

    @ViewBuilder
    private var headTitle: some View {
        if run.isLive {
            let label = run.activeStep.map { String(localized: "正在\($0.verb) \($0.target)") } ?? run.sentence
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                OrcaShimmerText(text: label, font: .system(size: 13.5))
                OrcaElapsedClock(startedAt: run.activeStep?.startedAt ?? run.startedAt)
            }
        } else if isStopped || run.hasInterruptedStep {
            let doneSteps = run.steps.filter { $0.state == .done }
            let stoppedLabel = doneSteps.isEmpty
                ? String(localized: "已停止")
                : String(localized: "\(OrcaTimelineBuilder.aggregatedSentence(for: doneSteps))（已停止）")
            Text(stoppedLabel)
                .font(.system(size: 13.5))
                .foregroundStyle(hovered ? MoMoPalette.ink : MoMoPalette.ink.opacity(0.52))
                .multilineTextAlignment(.leading)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(run.sentence)
                    .font(.system(size: 13.5))
                    .foregroundStyle(hovered ? MoMoPalette.ink : MoMoPalette.ink.opacity(0.52))
                    .multilineTextAlignment(.leading)
                Image(systemName: "checkmark")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(MoMoPalette.ink.opacity(0.48))
            }
        }
    }
}

struct AgentTaskDetailView: View {
    let store: RemoteTaskStore?
    let initialWork: ConversationWork
    let isPopover: Bool
    let onBack: (() -> Void)?
    let onDismissSheet: () -> Void

    #if os(iOS)
    private static let sheetHeaderMetrics: (top: CGFloat, titleSize: CGFloat, tracking: CGFloat) = (20, 17, -0.24)
    #else
    private static let sheetHeaderMetrics: (top: CGFloat, titleSize: CGFloat, tracking: CGFloat) = (14, 15.5, -0.18)
    #endif

    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .headline) private var sheetTitleSize: CGFloat = sheetHeaderMetrics.titleSize
    @ScaledMetric(relativeTo: .body) private var sheetBubbleSize: CGFloat = 14.5
    @State private var detail: ConversationWorkDetail?
    @State private var loadState: AgentTaskDetailLoadState = .loading
    @State private var stopping = false
    @State private var inFlightSendCount = 0
    @State private var actionError: String?
    @State private var fallbackNotice: String?
    @State private var previewAttachment: AgentAttachment?
    @State private var subInput = ""
    @State private var optimisticMessages: [ConversationWorkDetail.ThreadMessage] = []
    @State private var openReasoningIDs: Set<String> = []
    @State private var openSettledRunIDs: Set<String> = []
    @State private var liveRunOpen = true
    @State private var openStepIDs: Set<String> = []
    @State private var pollNonce: UInt64 = 0
    @State private var liveActivityAnchor: Double = Date().timeIntervalSince1970

    init(
        store: RemoteTaskStore?,
        initialWork: ConversationWork,
        isPopover: Bool = false,
        onJumpToMessage _: ((String) -> Void)? = nil,
        onBack: (() -> Void)? = nil,
        onDismissSheet: @escaping () -> Void
    ) {
        self.store = store
        self.initialWork = initialWork
        self.isPopover = isPopover
        self.onBack = onBack
        self.onDismissSheet = onDismissSheet
    }

    private static let notFoundMessage = String(localized: "这条任务已不存在")

    static func loadFailureMessage(
        for error: Error,
        connectionState: RemoteTaskStore.ConnectionState
    ) -> String {
        if connectionState == .authenticationRequired {
            return String(localized: "配对已失效，请重新连接")
        }
        if AgentTransportFailure.isCancelled(error) {
            return String(localized: "暂时无法连接 Mac，请稍后重试")
        }
        return ScheduledTaskPromptBuilder.userFacingError(
            error,
            notFoundMessage: notFoundMessage,
            fallbackMessage: String(localized: "暂时无法加载对话，请稍后重试")
        )
    }

    private var shouldContinuePolling: Bool {
        detail.map { $0.isActive || stopping || sending } ?? false
    }

    private var sending: Bool { inFlightSendCount > 0 }

    private var effectiveTitle: String {
        detail?.title ?? initialWork.title ?? String(localized: "后台任务")
    }

    private var effectiveStatus: String {
        (detail?.status ?? initialWork.state).lowercased()
    }

    private var isActive: Bool {
        if stopping { return false }
        if sending { return true }
        return detail?.isActive ?? initialWork.isPending
    }

    private var isStopped: Bool {
        !isActive && ["cancelled", "failed", "interrupted", "incomplete", "blocked"].contains(effectiveStatus)
    }

    private var stoppedFooterHint: LocalizedStringKey {
        switch effectiveStatus {
        case "cancelled": return "已停止，发消息就能继续"
        case "blocked": return "已暂停，发消息就能继续"
        default: return "执行中断，发消息就能继续"
        }
    }

    private var threadSurface: Color {
        isPopover ? MoMoPalette.pane : MoMoPalette.canvas
    }

    private var usesNativeSoftTopEdge: Bool {
        #if os(iOS)
        if #available(iOS 26, *) {
            return true
        }
        return false
        #else
        return false
        #endif
    }

    private var closeButtonFill: Color {
        MoMoPalette.ink.opacity(colorScheme == .dark ? 0.10 : 0.06)
    }

    private var snapshot: OrcaThreadSnapshot {
        OrcaTimelineBuilder.build(
            from: detail,
            fallbackWork: initialWork,
            optimisticUserMessages: optimisticMessages
        )
    }

    var body: some View {
        let snap = snapshot
        let activeLoadState: AgentTaskDetailLoadState = detail == nil ? loadState : .idle
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(snap.turns) { turn in
                            if turn.role == .user {
                                userTurnBubble(turn.text)
                            } else {
                                assistantTurnView(turn)
                            }
                        }

                        if !snap.attachments.isEmpty {
                            deliverablesRow(snap.attachments)
                        }

                        switch activeLoadState {
                        case .loading:
                            HStack(spacing: 6) {
                                Image(systemName: OrcaToolIcon.brain.sfSymbolName)
                                    .font(.system(size: 12))
                                    .foregroundStyle(MoMoPalette.ink.opacity(0.48))
                                    .frame(width: 14, height: 18)
                                OrcaShimmerText(text: String(localized: "加载中…"), font: .system(size: 13))
                                Spacer(minLength: 0)
                            }
                            .padding(.top, snap.turns.isEmpty ? 4 : 0)
                            .accessibilityIdentifier("activeTasks.detail.loading")

                        case .failed(let err):
                            HStack(spacing: 10) {
                                Image(systemName: "exclamationmark.circle")
                                    .font(.system(size: 13))
                                    .foregroundStyle(MoMoPalette.muted)
                                Text(err)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(MoMoPalette.muted)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button("重试") {
                                    retryLoadDetail()
                                }
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(MoMoPalette.ink)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(MoMoPalette.hoverFill, in: Capsule())
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("activeTasks.detail.retry")
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(MoMoPalette.paper, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(MoMoPalette.borderDefault, lineWidth: 0.5)
                            }
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("activeTasks.detail.loadError")

                        case .idle:
                            EmptyView()
                        }

                        if let liveReason = snap.liveReasoning {
                            OrcaReasoningRow(
                                block: liveReason,
                                isOpen: openReasoningIDs.contains(liveReason.id),
                                onToggle: { toggleSet(&openReasoningIDs, id: liveReason.id) }
                            )
                        }

                        if let liveRun = snap.liveRun {
                            OrcaToolRunRow(
                                run: liveRun,
                                isStopped: snap.isStopped && !isActive,
                                isOpen: liveRunOpen,
                                openStepIDs: openStepIDs,
                                onToggleRun: {
                                    withAnimation(.easeOut(duration: 0.16)) { liveRunOpen.toggle() }
                                },
                                onToggleStep: { toggleSet(&openStepIDs, id: $0) }
                            )
                        } else if isActive && snap.liveReasoning == nil && activeLoadState == .idle {
                            HStack(spacing: 6) {
                                Image(systemName: OrcaToolIcon.brain.sfSymbolName)
                                    .font(.system(size: 12))
                                    .foregroundStyle(MoMoPalette.ink.opacity(0.50))
                                    .frame(width: 14, height: 18)
                                OrcaShimmerText(text: String(localized: "正在思考"), font: .system(size: 13))
                                OrcaElapsedClock(startedAt: detail?.updatedAt ?? liveActivityAnchor)
                                Spacer(minLength: 0)
                            }
                        }

                        if isStopped && activeLoadState == .idle {
                            Text(stoppedFooterHint)
                                .font(.system(size: 12.5))
                                .foregroundStyle(MoMoPalette.tertiaryInk)
                                .padding(.top, 2)
                        }

                        if let notice = fallbackNotice, !notice.isEmpty {
                            HStack(spacing: 8) {
                                Text(notice)
                                    .font(.system(size: 12))
                                    .foregroundStyle(MoMoPalette.ink)
                                Spacer(minLength: 4)
                                Button("回到主对话") {
                                    fallbackNotice = nil
                                    onDismissSheet()
                                }
                                .font(.system(size: 11.5, weight: .semibold))
                                .buttonStyle(.plain)
                                .foregroundStyle(MoMoPalette.ink)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(MoMoPalette.paper, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(MoMoPalette.borderDefault, lineWidth: 0.5)
                            }
                        }

                        if let err = actionError, !err.isEmpty {
                            HStack(spacing: 8) {
                                Text(err)
                                    .font(.system(size: 12))
                                    .foregroundStyle(MoMoPalette.failure)
                                Spacer(minLength: 4)
                                Button("知道了") { actionError = nil }
                                    .font(.system(size: 11.5, weight: .medium))
                                    .buttonStyle(.plain)
                                    .foregroundStyle(MoMoPalette.muted)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(MoMoPalette.failureBackground, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }

                        Color.clear
                            .frame(height: 1)
                            .id("orca.thread.bottom")
                    }
                    .padding(.horizontal, isPopover ? 14 : 20)
                    .padding(.top, usesNativeSoftTopEdge ? (isPopover ? 10 : 8) : 12)
                    .padding(.bottom, isPopover ? 16 : 24)
                }
                .scrollBounceBehavior(.basedOnSize)
                #if os(iOS)
                .scrollDismissesKeyboard(.interactively)
                #endif
                .onChange(of: snap.turns.count) { _, _ in
                    withAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo("orca.thread.bottom", anchor: .bottom)
                    }
                }
                .onChange(of: snap.liveRun?.steps.count ?? 0) { _, _ in
                    withAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo("orca.thread.bottom", anchor: .bottom)
                    }
                }
            }
            .momoScrollEdgeFade(
                top: usesNativeSoftTopEdge ? 0 : 10,
                bottom: 16,
                surface: threadSurface
            )
            .phoneScrollHeader {
                threadTopBar
            }

            subthreadComposerBar
        }
        .background(threadSurface.ignoresSafeArea())
        .clientAttachmentPreviewPresenter($previewAttachment, store: store)
        .onChange(of: initialWork.id) { _, _ in
            detail = nil
            loadState = .loading
            stopping = false
            inFlightSendCount = 0
            actionError = nil
            fallbackNotice = nil
            subInput = ""
            optimisticMessages = []
            openReasoningIDs = []
            openSettledRunIDs = []
            liveRunOpen = true
            openStepIDs = []
            liveActivityAnchor = Date().timeIntervalSince1970
        }
        .onChange(of: store?.connectionReadyRevision ?? 0) { _, _ in
            if detail == nil, case .failed(let msg) = loadState, msg != Self.notFoundMessage {
                retryLoadDetail()
            }
        }
        .task(id: "\(initialWork.id)-\(pollNonce)") {
            await fetchDetail(interactive: true)
            while !Task.isCancelled, shouldContinuePolling {
                try? await Task.sleep(for: .milliseconds(1600))
                guard !Task.isCancelled, shouldContinuePolling else { break }
                await fetchDetail(interactive: false)
            }
        }
    }

    private var threadTopBar: some View {
        HStack(spacing: 10) {
            if let onBack {
                Button(action: onBack) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(MoMoPalette.muted)
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle().inset(by: -7))
                }
                .buttonStyle(.plain)
                .padding(.leading, -10)
                .padding(.trailing, -4)
                .accessibilityLabel("返回")
                .accessibilityIdentifier("activeTasks.detail.back")
            }

            HStack(spacing: 8) {
                if isActive {
                    CalmRunningDot()
                } else if isStopped {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(MoMoPalette.failure)
                        .frame(width: 6.5, height: 6.5)
                        .accessibilityHidden(true)
                }

                Text(effectiveTitle)
                    .font(.system(size: isPopover ? 14 : sheetTitleSize, weight: .semibold))
                    .tracking(isPopover ? 0 : Self.sheetHeaderMetrics.tracking)
                    .foregroundStyle(MoMoPalette.ink)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !isPopover {
                Button(action: onDismissSheet) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(MoMoPalette.muted)
                        .frame(width: 30, height: 30)
                        .background(closeButtonFill, in: Circle())
                        .contentShape(Rectangle().inset(by: -7))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
                .accessibilityIdentifier("activeTasks.detail.close")
            }
        }
        .padding(.horizontal, isPopover ? 14 : 20)
        .padding(.top, isPopover ? 12 : Self.sheetHeaderMetrics.top)
        .padding(.bottom, isPopover ? 10 : 12)
    }

    private func userTurnBubble(_ text: String) -> some View {
        let bubbleShape = UnevenRoundedRectangle(
            topLeadingRadius: 20,
            bottomLeadingRadius: 20,
            bottomTrailingRadius: 6,
            topTrailingRadius: 20,
            style: .continuous
        )
        return HStack {
            Spacer(minLength: isPopover ? 32 : 44)
            Text(text)
                .font(.system(size: isPopover ? 13.5 : sheetBubbleSize))
                .lineSpacing(3.5)
                .foregroundStyle(MoMoPalette.userBubbleInk)
                .textSelection(.enabled)
                .padding(.horizontal, isPopover ? 13.5 : 14.5)
                .padding(.vertical, 9.5)
                .background(MoMoPalette.userBubbleFill, in: bubbleShape)
                .overlay {
                    bubbleShape
                        .strokeBorder(MoMoPalette.borderDefault, lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
        }
    }

    private func assistantTurnView(_ turn: OrcaThreadTurn) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let reasoning = turn.reasoning {
                OrcaReasoningRow(
                    block: reasoning,
                    isOpen: openReasoningIDs.contains(reasoning.id),
                    onToggle: { toggleSet(&openReasoningIDs, id: reasoning.id) }
                )
            }

            if let toolRun = turn.toolRun {
                OrcaToolRunRow(
                    run: toolRun,
                    isStopped: toolRun.hasInterruptedStep,
                    isOpen: openSettledRunIDs.contains(toolRun.id),
                    openStepIDs: openStepIDs,
                    onToggleRun: { toggleSet(&openSettledRunIDs, id: toolRun.id) },
                    onToggleStep: { toggleSet(&openStepIDs, id: $0) }
                )
            }

            if !turn.text.isEmpty {
                MarkdownReadingView(
                    markdown: turn.text,
                    accessibilityID: "activeTasks.detail.turn.\(turn.id)",
                    style: .compactReport
                )
                .equatable()
            }
        }
    }

    private func deliverablesRow(_ attachments: [AgentAttachment]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(attachments) { item in
                Button {
                    previewAttachment = item
                } label: {
                    HStack(spacing: 10) {
                        Text(item.displayFormat)
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(MoMoPalette.ink)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(MoMoPalette.hoverFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                        VStack(alignment: .leading, spacing: 1.5) {
                            Text(item.name)
                                .font(.system(size: isPopover ? 12.5 : 13, weight: .medium))
                                .foregroundStyle(MoMoPalette.ink)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(item.displaySize)
                                .font(.system(size: 11))
                                .foregroundStyle(MoMoPalette.muted)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(MoMoPalette.tertiaryInk)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 9)
                    .background(MoMoPalette.paper, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(MoMoPalette.borderDefault, lineWidth: 0.5)
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("预览附件：\(item.name)")
                .accessibilityIdentifier("activeTasks.detail.attachment.\(item.id)")
            }
        }
    }

    private var subthreadComposerBar: some View {
        let hasText = !subInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let canCancel = detail?.cancellable ?? (initialWork.cancellable ?? true)
        let showStop = !hasText && isActive && !sending && canCancel
        let actionReady = (hasText || showStop) && store?.canContactServer == true && !stopping

        return HStack(alignment: .bottom, spacing: 6) {
            composerTextField
                .padding(.leading, 15)
                .padding(.vertical, isPopover ? 8.5 : 9.5)

            Button {
                if hasText {
                    sendSubthreadMessage()
                } else if showStop {
                    stopSubthread()
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(actionReady ? MoMoPalette.ink : MoMoPalette.surface)
                        .frame(width: 34, height: 34)
                    if showStop {
                        RoundedRectangle(cornerRadius: 2.2, style: .continuous)
                            .fill(actionReady ? MoMoPalette.canvas : MoMoPalette.tertiaryInk)
                            .frame(width: 10.5, height: 10.5)
                    } else {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundStyle(actionReady ? MoMoPalette.canvas : MoMoPalette.tertiaryInk)
                    }
                }
                .frame(width: 38, height: 38)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!actionReady)
            .accessibilityLabel(showStop ? "停止" : "发送")
            .accessibilityIdentifier(showStop ? "activeTasks.detail.stop" : "activeTasks.detail.send")
        }
        .padding(4)
        .frame(minHeight: 46)
        .background {
            RoundedRectangle(cornerRadius: 23, style: .continuous)
                .fill(MoMoPalette.paper)
                .shadow(
                    color: colorScheme == .dark ? .clear : Color.black.opacity(0.025),
                    radius: 3,
                    x: 0,
                    y: 1
                )
        }
        .overlay {
            RoundedRectangle(cornerRadius: 23, style: .continuous)
                .strokeBorder(MoMoPalette.borderDefault, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .padding(.horizontal, isPopover ? 12 : 14)
        .padding(.top, 6)
        .padding(.bottom, isPopover ? 12 : 14)
        .background(threadSurface)
    }

    @ViewBuilder
    private var composerTextField: some View {
        let field = TextField("发消息…", text: $subInput, axis: .vertical)
            .textFieldStyle(.plain)
            .font(.system(size: isPopover ? 14 : 15))
            .foregroundStyle(MoMoPalette.ink)
            .lineLimit(1...4)
            .accessibilityIdentifier("activeTasks.detail.input")
        #if os(macOS)
        ComposerReturnKeyHandler(send: sendSubthreadMessage) {
            field
        }
        #else
        field
        #endif
    }

    private func toggleSet(_ set: inout Set<String>, id: String) {
        withAnimation(.easeOut(duration: 0.16)) {
            if set.contains(id) {
                set.remove(id)
            } else {
                set.insert(id)
            }
        }
    }

    private func retryLoadDetail() {
        loadState = .loading
        pollNonce &+= 1
    }

    private func fetchDetail(interactive: Bool = true) async {
        guard let store else {
            loadState = .idle
            return
        }
        let targetWorkID = initialWork.id
        guard store.canContactServer else {
            if detail == nil && initialWork.id == targetWorkID {
                loadState = .failed(Self.loadFailureMessage(
                    for: URLError(.userAuthenticationRequired),
                    connectionState: store.connectionState
                ))
            }
            return
        }
        do {
            let loaded = try await store.fetchWorkDetail(id: targetWorkID, interactive: interactive)
            guard !Task.isCancelled, initialWork.id == targetWorkID else { return }
            detail = loaded
            loadState = .idle
            optimisticMessages.removeAll { OrcaTimelineBuilder.isMessageEchoed($0, in: loaded.threadMessages) }
        } catch {
            guard !Task.isCancelled, initialWork.id == targetWorkID else { return }
            if detail == nil {
                loadState = .failed(Self.loadFailureMessage(for: error, connectionState: store.connectionState))
            }
        }
    }

    private func sendSubthreadMessage() {
        let trimmed = subInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let store, store.canContactServer else { return }
        let opID = UUID()
        let nowTs = Date().timeIntervalSince1970
        let nextTurn = max(1, (detail?.turnCount ?? 1) + 1)
        let optimistic = ConversationWorkDetail.ThreadMessage(
            id: opID.uuidString.lowercased(),
            role: "user",
            text: trimmed,
            turn: nextTurn,
            timestamp: nowTs
        )
        subInput = ""
        actionError = nil
        fallbackNotice = nil
        inFlightSendCount += 1
        stopping = false
        liveRunOpen = true
        liveActivityAnchor = nowTs
        optimisticMessages.append(optimistic)

        let targetWorkID = initialWork.id
        Task {
            defer {
                if initialWork.id == targetWorkID {
                    inFlightSendCount = max(0, inFlightSendCount - 1)
                }
            }
            do {
                let response = try await store.sendWorkMessage(id: targetWorkID, content: trimmed, operationID: opID)
                guard initialWork.id == targetWorkID else { return }
                if response.mode == "fallback" {
                    optimisticMessages.removeAll { $0.id == optimistic.id }
                    fallbackNotice = String(localized: "已转至主对话继续处理")
                } else {
                    if detail == nil { loadState = .loading }
                    pollNonce &+= 1
                }
            } catch {
                guard initialWork.id == targetWorkID else { return }
                optimisticMessages.removeAll { $0.id == optimistic.id }
                if subInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    subInput = trimmed
                }
                actionError = ScheduledTaskPromptBuilder.userFacingError(
                    error,
                    notFoundMessage: Self.notFoundMessage
                )
            }
        }
    }

    private func stopSubthread() {
        guard let store, store.canContactServer, !stopping else { return }
        let targetWorkID = initialWork.id
        let gen = detail?.executionGeneration ?? initialWork.executionGeneration ?? 1
        stopping = true
        actionError = nil
        Task {
            let err = await store.cancelBackgroundWorkByID(targetWorkID, generation: gen)
            guard initialWork.id == targetWorkID else { return }
            if let err, !err.isEmpty {
                actionError = err
            }
            await fetchDetail()
            if initialWork.id == targetWorkID {
                stopping = false
            }
        }
    }
}

private struct ScheduledGroupedCard<Content: View>: View {
    let isPopover: Bool
    let content: Content

    init(isPopover: Bool, @ViewBuilder content: () -> Content) {
        self.isPopover = isPopover
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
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
        let cardContent = content()
        return ScheduledGroupedCard(isPopover: isPopover) {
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
                cardContent
            }
            .padding(14)
        }
    }
}

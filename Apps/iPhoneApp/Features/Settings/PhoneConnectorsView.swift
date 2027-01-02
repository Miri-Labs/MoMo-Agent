import SafariServices
import SwiftUI
import UIKit
import MoMoAgentClient

// MARK: - Unified Connectors Model & Pure State Resolution (Unit-Testable)

enum PhoneDeviceConnectorItem: String, CaseIterable, Identifiable {
    case calendar
    case reminders
    case health
    case visits
    case motion
    case telemetry

    var id: String { rawValue }

    var sourceKind: PhoneSourceKind? {
        switch self {
        case .calendar: .calendar
        case .reminders: .reminders
        case .visits: .visits
        case .motion: .motion
        case .health, .telemetry: nil
        }
    }

    var title: String {
        switch self {
        case .calendar: String(localized: "日历")
        case .reminders: String(localized: "提醒事项")
        case .health: String(localized: "健康")
        case .visits: String(localized: "到访地点")
        case .motion: String(localized: "运动与出行")
        case .telemetry: String(localized: "设备电量与状态")
        }
    }

    var scope: String {
        switch self {
        case .calendar:
            String(localized: "只读同步近 7 天日程，用于会前提醒与安排问答，不会修改日历。")
        case .reminders:
            String(localized: "只读同步未完成的待办事项，帮助 MoMo 梳理优先级与临期提醒。")
        case .health:
            String(localized: "同步近 7 天睡眠、运动与心率等基础健康摘要到你的 Mac，用于对话问答与作息关怀。")
        case .visits:
            String(localized: "同步近 7 天停留与常去地点，帮助 MoMo 结合场景整理记忆与提醒。")
        case .motion:
            String(localized: "只读同步近 24 小时步行、骑行或乘车状态，帮助 MoMo 避开通勤打扰。")
        case .telemetry:
            String(localized: "同步 iPhone 与配对 Apple Watch 的电量、充电与连接状态到本机 Mac，帮助 MoMo 在合适时机提醒充电，无需额外系统权限。")
        }
    }

    var accessibilityRowID: String { "connectors.device.\(rawValue)" }
    var accessibilityConnectID: String { "connectors.device.connect.\(rawValue)" }

    var accessibilitySettingsID: String {
        switch self {
        case .calendar, .reminders, .visits, .motion:
            "source.\(rawValue).settings"
        case .health:
            "health.settings"
        case .telemetry:
            "deviceTelemetry.settings"
        }
    }
}

enum PhoneDeviceConnectorTrailingState: Equatable {
    case syncing
    case connected
    case foregroundOnly
    case needsPermission
    case unavailable
    case pendingRemoval
    case authorize
    case connect
}

enum PhoneConnectorsSummary {
    static func connectedCount(
        deviceTelemetryEnabled: Bool,
        healthEnabled: Bool,
        enabledSourceCount: Int,
        remoteSnapshot: ConnectorsStatusSnapshot?
    ) -> Int {
        var total = max(0, enabledSourceCount)
        if deviceTelemetryEnabled { total += 1 }
        if healthEnabled { total += 1 }
        if remoteSnapshot?.connectors.email.connected == true { total += 1 }
        if remoteSnapshot?.connectors.feishu.connected == true { total += 1 }
        return total
    }

    static func deviceTrailingState(
        enabled: Bool,
        authorization: String,
        canPrompt: Bool,
        available: Bool,
        deletionPending: Bool,
        busy: Bool
    ) -> PhoneDeviceConnectorTrailingState {
        if busy { return .syncing }
        if enabled {
            if !available || authorization == "unavailable" { return .unavailable }
            switch authorization {
            case "foreground_only":
                return .foregroundOnly
            case "needs_permission", "temporarily_unavailable":
                return .needsPermission
            default:
                return .connected
            }
        }
        if deletionPending { return .pendingRemoval }
        if !available || authorization == "unavailable" { return .unavailable }
        if !canPrompt && authorization == "needs_permission" { return .authorize }
        return .connect
    }
}

private enum ConnectorChrome {
    static var actionBlue: Color { Color(uiColor: .systemBlue) }

    static let syncFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm"
        return fmt
    }()

    static func syncSummary(countText: String, lastSynced: Double?) -> String {
        var parts = [countText]
        if let lastSynced {
            parts.append(String(localized: "同步于 \(syncFormatter.string(from: Date(timeIntervalSince1970: lastSynced)))"))
        }
        return parts.joined(separator: " · ")
    }
}

private enum PhoneMailProvider: String, CaseIterable, Identifiable {
    case gmail
    case outlook

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .gmail: "Gmail"
        case .outlook: "Outlook"
        }
    }

    var capabilitySummary: String {
        String(localized: "由 Mac 后端只读同步最近 7 天收件箱邮件，帮助 MoMo 整理记忆与今日回顾。")
    }
}

private struct PhoneEmailKeySetupRequest: Identifiable {
    enum Mode {
        case connect(PhoneMailProvider)
        case replaceKey
    }

    let id = UUID()
    let mode: Mode
    let keyRejected: Bool

    var targetProvider: PhoneMailProvider? {
        if case .connect(let provider) = mode { return provider }
        return nil
    }
}

private struct PhoneOAuthSessionURL: Identifiable {
    let id = UUID()
    let url: URL
}

// MARK: - Unified Connectors View

struct PhoneConnectorsView: View {
    let remoteAgent: PhoneRemoteAgent

    @State private var loading = false
    @State private var loadError: String?
    @State private var busyProvider: PhoneMailProvider?
    @State private var syncingConnector: String?
    @State private var checkingEmail = false
    @State private var emailError: String?
    @State private var feishuNotice: String?
    @State private var setupRequest: PhoneEmailKeySetupRequest?
    @State private var managingDeviceItem: PhoneDeviceConnectorItem?
    @State private var managingProvider: PhoneMailProvider?
    @State private var showingFeishuManage = false
    @State private var disconnectingConnector: String?
    @State private var oauthSession: PhoneOAuthSessionURL?
    @State private var polling = true
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme

    private var dataClient: AgentClient? { remoteAgent.backendDataClient }
    private var snapshot: ConnectorsStatusSnapshot? { remoteAgent.connectorsSnapshot }
    private var emailStatus: ConnectorsStatusSnapshot.EmailStatus? { snapshot?.connectors.email }
    private var feishuStatus: ConnectorsStatusSnapshot.FeishuStatus? { snapshot?.connectors.feishu }

    private var activeMailProvider: PhoneMailProvider? {
        guard let emailStatus, emailStatus.connected else { return nil }
        return PhoneMailProvider(rawValue: emailStatus.provider)
    }

    private var pendingMailProvider: PhoneMailProvider? {
        guard let emailStatus, emailStatus.pending, !emailStatus.connected else { return nil }
        return PhoneMailProvider(rawValue: emailStatus.provider)
    }

    private var availableDeviceItems: [PhoneDeviceConnectorItem] {
        PhoneDeviceConnectorItem.allCases.filter { item in
            switch item {
            case .calendar, .reminders, .visits, .motion:
                remoteAgent.sources != nil
            case .health:
                remoteAgent.health != nil
            case .telemetry:
                remoteAgent.deviceTelemetry != nil
            }
        }
    }

    private var hasDeviceSection: Bool {
        !availableDeviceItems.isEmpty || remoteAgent.sourcesFailure != nil
    }

    var body: some View {
        Group {
            if dataClient == nil && !hasDeviceSection {
                ContentUnavailableView {
                    Label("尚未连接 Mac", systemImage: "link")
                } description: {
                    Text("配对并连接 Mac 后，即可在手机上管理你的设备、邮箱与飞书连接器。")
                }
                .phonePageSurface()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        if hasDeviceSection { deviceSection }
                        if dataClient != nil {
                            mailSection
                            feishuSection
                        }
                        if let loadError, !loadError.isEmpty {
                            Text(loadError)
                                .font(.footnote)
                                .foregroundStyle(MoMoPalette.failure)
                                .padding(.horizontal, 6)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 32)
                }
                .background(MoMoPalette.sheetBackdrop.ignoresSafeArea())
                .refreshable {
                    await refreshStatus()
                }
            }
        }
        .navigationTitle("连接器")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("settings.connectors.page")
        .task(id: "\(remoteAgent.desktopClientID.uuidString)-\(remoteAgent.connectionManager.state == .ready)") {
            await refreshStatus()
        }
        .task(id: emailStatus?.pending) {
            guard emailStatus?.pending == true else { return }
            polling = true
            for _ in 0..<72 {
                do { try await Task.sleep(for: .milliseconds(2500)) } catch { return }
                guard polling, !Task.isCancelled else { return }
                if busyProvider == nil && !checkingEmail {
                    await checkPendingEmail(automatic: true)
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            if let sources = remoteAgent.sources {
                sources.refreshAuthorizationState()
                let failingKinds = PhoneSourceKind.allCases.filter {
                    sources.preference($0).enabled && sources.failures[$0] != nil
                }
                if !failingKinds.isEmpty {
                    Task {
                        for kind in failingKinds {
                            await sources.refresh(kind, skipIfUnchanged: true)
                        }
                    }
                }
            }
            if emailStatus?.pending == true, busyProvider == nil, !checkingEmail {
                Task { await checkPendingEmail(automatic: true) }
            }
        }
        .sheet(item: $managingDeviceItem) { item in
            PhoneDeviceConnectorManageSheet(item: item, remoteAgent: remoteAgent)
                .tint(MoMoPalette.ink)
        }
        .sheet(item: $setupRequest) { request in
            if let client = dataClient {
                PhoneEmailConnectSetupSheet(
                    client: client,
                    request: request,
                    onKeySaved: { await refreshStatus() },
                    onProceedAuthorize: { provider in Task { await startEmailOAuth(for: provider) } }
                )
                .tint(MoMoPalette.ink)
            }
        }
        .sheet(item: $managingProvider) { provider in
            PhoneEmailManageSheet(
                provider: provider,
                status: emailStatus,
                syncing: syncingConnector == "email",
                checking: checkingEmail,
                busy: busyProvider != nil,
                onConnect: {
                    managingProvider = nil
                    handleConnectTap(for: provider)
                },
                onResumeAuthorize: {
                    managingProvider = nil
                    Task { await startEmailOAuth(for: provider) }
                },
                onCheckConnection: { Task { await checkPendingEmail(automatic: false) } },
                onSync: { Task { await syncConnector("email") } },
                onReplaceKey: {
                    managingProvider = nil
                    setupRequest = PhoneEmailKeySetupRequest(mode: .replaceKey, keyRejected: false)
                },
                onCancelPending: {
                    managingProvider = nil
                    Task { await disconnectConnector("email") }
                },
                onRequestDisconnect: {
                    managingProvider = nil
                    disconnectingConnector = "email"
                }
            )
            .tint(MoMoPalette.ink)
        }
        .sheet(item: $oauthSession, onDismiss: {
            Task { await checkPendingEmail(automatic: true) }
        }) { session in
            PhoneSafariAuthSheet(url: session.url)
                .ignoresSafeArea()
        }
        .sheet(isPresented: $showingFeishuManage) {
            PhoneFeishuManageSheet(
                status: feishuStatus,
                syncing: syncingConnector == "feishu",
                canAskMoMo: remoteAgent.store != nil,
                notice: feishuNotice,
                onAskMoMo: { askMoMoForFeishu(reconnect: $0) },
                onSync: { Task { await syncConnector("feishu") } },
                onRequestDisconnect: {
                    showingFeishuManage = false
                    disconnectingConnector = "feishu"
                }
            )
            .tint(MoMoPalette.ink)
        }
        .confirmationDialog(
            "断开账号连接？",
            isPresented: Binding(
                get: { disconnectingConnector != nil },
                set: { if !$0 { disconnectingConnector = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = disconnectingConnector {
                Button("断开连接", role: .destructive) {
                    disconnectingConnector = nil
                    Task { await disconnectConnector(target) }
                }
                Button("取消", role: .cancel) {
                    disconnectingConnector = nil
                }
            }
        } message: {
            if disconnectingConnector == "email" {
                let label = emailStatus?.accountLabel ?? ""
                Text(
                    label.isEmpty
                        ? "MoMo 将无法再访问这个邮箱，已同步的邮件内容会保留。"
                        : "MoMo 将无法再访问 \(label)，已同步的邮件内容会保留。"
                )
            } else {
                Text("MoMo 将无法再同步飞书消息和云文档，已同步的内容会保留。")
            }
        }
    }

    // MARK: - Group Section & Unified Row Templates

    private func groupSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content,
        @ViewBuilder footer: () -> some View = { EmptyView() }
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: title)
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(MoMoPalette.ink)
                .padding(.horizontal, 4)
                .padding(.bottom, 10)
                .accessibilityAddTraits(.isHeader)

            VStack(spacing: 0) {
                content()
            }
            .background(MoMoPalette.sheetCard, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(
                        colorScheme == .dark ? Color.white.opacity(0.06) : MoMoPalette.ink.opacity(0.045),
                        lineWidth: 0.5
                    )
                    .allowsHitTesting(false)
            }
            .shadow(
                color: colorScheme == .dark ? .clear : Color.black.opacity(0.028),
                radius: 2,
                x: 0,
                y: 1
            )

            footer()
        }
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(MoMoPalette.line)
            .frame(height: 0.5)
            .padding(.leading, 65)
    }

    private var remoteStatusPlaceholderRow: some View {
        HStack(spacing: 12) {
            if loading { ProgressView().controlSize(.small) }
            Text(loading ? "正在读取连接状态…" : "暂时无法读取连接状态")
                .font(.subheadline)
                .foregroundStyle(MoMoPalette.muted)
            Spacer()
            if !loading {
                Button("重试") { Task { await refreshStatus() } }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(ConnectorChrome.actionBlue)
                    .buttonStyle(ConnectorActionButtonStyle())
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 58)
    }

    @ViewBuilder
    private func splitActionRow<Icon: View>(
        title: String,
        subtitle: String? = nil,
        subtitleColor: Color = MoMoPalette.muted,
        rowAccessibilityID: String,
        actionTitle: String,
        actionAccessibilityID: String,
        actionDisabled: Bool = false,
        @ViewBuilder icon: () -> Icon,
        onRowTap: @escaping () -> Void,
        onActionTap: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 0) {
            Button(action: onRowTap) {
                rowLeadingContent(title: title, subtitle: subtitle, subtitleColor: subtitleColor, icon: icon)
                    .padding(.leading, 16)
                    .padding(.vertical, 10)
                    .frame(minHeight: 58)
                    .contentShape(Rectangle())
            }
            .buttonStyle(ConnectorRowPressButtonStyle())
            .accessibilityIdentifier(rowAccessibilityID)

            Button(action: onActionTap) {
                Text(verbatim: actionTitle)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(ConnectorChrome.actionBlue)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 58)
                    .contentShape(Rectangle())
            }
            .buttonStyle(ConnectorActionButtonStyle())
            .disabled(actionDisabled)
            .accessibilityIdentifier(actionAccessibilityID)
        }
    }

    private func fullStatusRow<Icon: View, Trailing: View>(
        title: String,
        subtitle: String? = nil,
        subtitleColor: Color = MoMoPalette.muted,
        rowAccessibilityID: String,
        @ViewBuilder icon: () -> Icon,
        @ViewBuilder trailing: () -> Trailing,
        onTap: @escaping () -> Void
    ) -> some View {
        Button(action: onTap) {
            HStack(spacing: 13) {
                rowLeadingContent(title: title, subtitle: subtitle, subtitleColor: subtitleColor, icon: icon)
                trailing()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(ConnectorRowPressButtonStyle())
        .accessibilityIdentifier(rowAccessibilityID)
    }

    private func rowLeadingContent<Icon: View>(
        title: String,
        subtitle: String?,
        subtitleColor: Color,
        @ViewBuilder icon: () -> Icon
    ) -> some View {
        HStack(spacing: 13) {
            icon()
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .font(.system(size: 16.5))
                    .foregroundStyle(MoMoPalette.ink)
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(verbatim: subtitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(subtitleColor)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
        }
    }

    private func statusPill(dot: Color?, text: String, textColor: Color) -> some View {
        HStack(spacing: 6) {
            if let dot {
                Circle()
                    .fill(dot)
                    .frame(width: 6.5, height: 6.5)
            }
            Text(verbatim: text)
                .font(.system(size: 14))
                .foregroundStyle(textColor)
                .lineLimit(1)
            rowChevron
        }
    }

    private var rowChevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(MoMoPalette.tertiaryInk)
            .accessibilityHidden(true)
    }

    // MARK: - Your Device Section (6 Items)

    private var deviceSection: some View {
        let items = availableDeviceItems
        return groupSection(String(localized: "你的设备")) {
            if items.isEmpty, let failure = remoteAgent.sourcesFailure, !failure.isEmpty {
                Text(verbatim: failure)
                    .font(.subheadline)
                    .foregroundStyle(MoMoPalette.failure)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
            } else {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    if index > 0 { rowDivider }
                    deviceRow(for: item)
                }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("仅在你开启后同步到本机 Mac，用于对话问答与主动提醒。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(MoMoPalette.muted)
                if !items.isEmpty, let failure = remoteAgent.sourcesFailure, !failure.isEmpty {
                    Text(verbatim: failure)
                        .font(.system(size: 12.5))
                        .foregroundStyle(MoMoPalette.failure)
                }
            }
            .padding(.horizontal, 6)
            .padding(.top, 9)
        }
    }

    private func deviceTrailingState(for item: PhoneDeviceConnectorItem) -> PhoneDeviceConnectorTrailingState {
        switch item {
        case .calendar, .reminders, .visits, .motion:
            guard let kind = item.sourceKind, let sources = remoteAgent.sources else { return .unavailable }
            let pref = sources.preference(kind)
            let auth = sources.authorization(kind)
            return PhoneConnectorsSummary.deviceTrailingState(
                enabled: pref.enabled,
                authorization: auth,
                canPrompt: sources.canPromptAuthorization(kind),
                available: auth != "unavailable",
                deletionPending: !pref.enabled && pref.pending != nil,
                busy: sources.busy.contains(kind)
            )
        case .health:
            guard let health = remoteAgent.health else { return .unavailable }
            return PhoneConnectorsSummary.deviceTrailingState(
                enabled: health.enabled,
                authorization: health.available ? "enabled" : "unavailable",
                canPrompt: true,
                available: health.available,
                deletionPending: health.deletionPending,
                busy: health.isSyncing
            )
        case .telemetry:
            guard let telemetry = remoteAgent.deviceTelemetry else { return .unavailable }
            return PhoneConnectorsSummary.deviceTrailingState(
                enabled: telemetry.enabled,
                authorization: "enabled",
                canPrompt: true,
                available: true,
                deletionPending: telemetry.deletionPending,
                busy: telemetry.isSyncing
            )
        }
    }

    @ViewBuilder
    private func deviceRow(for item: PhoneDeviceConnectorItem) -> some View {
        let state = deviceTrailingState(for: item)
        switch state {
        case .connect, .authorize:
            splitActionRow(
                title: item.title,
                rowAccessibilityID: item.accessibilityRowID,
                actionTitle: state == .authorize ? String(localized: "去授权") : String(localized: "连接"),
                actionAccessibilityID: item.accessibilityConnectID,
                icon: { PhoneDeviceConnectorIcon(item: item, size: 36) },
                onRowTap: { managingDeviceItem = item },
                onActionTap: {
                    if state == .connect { triggerDeviceConnect(item) }
                    else { managingDeviceItem = item }
                }
            )
        default:
            fullStatusRow(
                title: item.title,
                rowAccessibilityID: item.accessibilityRowID,
                icon: { PhoneDeviceConnectorIcon(item: item, size: 36) },
                trailing: { deviceStatusPill(state) },
                onTap: { managingDeviceItem = item }
            )
        }
    }

    @ViewBuilder
    private func deviceStatusPill(_ state: PhoneDeviceConnectorTrailingState) -> some View {
        switch state {
        case .syncing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                rowChevron
            }
        case .connected:
            statusPill(dot: MoMoPalette.liveDot, text: String(localized: "已连接"), textColor: MoMoPalette.muted)
        case .foregroundOnly:
            statusPill(dot: MoMoPalette.amberDot, text: String(localized: "仅前台"), textColor: MoMoPalette.amberText)
        case .needsPermission:
            statusPill(dot: MoMoPalette.amberDot, text: String(localized: "需系统权限"), textColor: MoMoPalette.amberText)
        case .unavailable:
            statusPill(dot: nil, text: String(localized: "不可用"), textColor: MoMoPalette.muted)
        case .pendingRemoval:
            statusPill(dot: nil, text: String(localized: "待移除"), textColor: MoMoPalette.muted)
        case .authorize, .connect:
            EmptyView()
        }
    }

    // MARK: - Mail Section (Gmail & Outlook)

    private var mailSection: some View {
        let hasReconnect = emailStatus?.needsReconnect == true
        let errorMessage = emailError ?? emailStatus?.lastError
        let hasError = !(errorMessage ?? "").isEmpty
        return groupSection(String(localized: "邮箱")) {
            if emailStatus == nil {
                remoteStatusPlaceholderRow
            } else {
                ForEach(Array(PhoneMailProvider.allCases.enumerated()), id: \.element.id) { index, provider in
                    if index > 0 { rowDivider }
                    mailProviderRow(for: provider)
                }
            }
        } footer: {
            if hasReconnect || hasError {
                VStack(alignment: .leading, spacing: 6) {
                    if hasReconnect {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.footnote)
                                .foregroundStyle(MoMoPalette.amberDot)
                            Text("旧邮箱连接需要重新授权，已同步的邮件仍可搜索。")
                                .font(.system(size: 12.5))
                                .foregroundStyle(MoMoPalette.muted)
                        }
                    }
                    if let msg = errorMessage, !msg.isEmpty {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundStyle(MoMoPalette.failure)
                            Text(msg)
                                .font(.system(size: 12.5))
                                .foregroundStyle(MoMoPalette.failure)
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.top, 9)
            }
        }
    }

    @ViewBuilder
    private func mailProviderRow(for provider: PhoneMailProvider) -> some View {
        let isConnected = activeMailProvider == provider
        let isPending = pendingMailProvider == provider
        let otherConnected = activeMailProvider != nil && activeMailProvider != provider
        let isStartingThis = busyProvider == provider
        let rowID = "connectors.email.\(provider.rawValue)"

        if !isConnected && !isPending && !isStartingThis && !otherConnected {
            splitActionRow(
                title: provider.displayName,
                rowAccessibilityID: rowID,
                actionTitle: String(localized: "连接"),
                actionAccessibilityID: "connectors.email.connect.\(provider.rawValue)",
                actionDisabled: busyProvider != nil,
                icon: { PhoneEmailProviderIcon(provider: provider, size: 36) },
                onRowTap: { managingProvider = provider },
                onActionTap: { handleConnectTap(for: provider) }
            )
        } else {
            fullStatusRow(
                title: provider.displayName,
                subtitle: otherConnected ? activeMailProvider.map { String(localized: "当前已连接 \($0.displayName)") } : nil,
                rowAccessibilityID: rowID,
                icon: { PhoneEmailProviderIcon(provider: provider, size: 36) },
                trailing: {
                    if isConnected {
                        statusPill(dot: MoMoPalette.liveDot, text: String(localized: "已连接"), textColor: MoMoPalette.muted)
                    } else if isPending || isStartingThis {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(isStartingThis ? "正在打开授权…" : "正在授权…")
                                .font(.system(size: 14))
                                .foregroundStyle(MoMoPalette.muted)
                            rowChevron
                        }
                    } else if otherConnected {
                        Text("管理")
                            .font(.system(size: 14.5))
                            .foregroundStyle(MoMoPalette.muted)
                    }
                },
                onTap: { managingProvider = provider }
            )
        }
    }

    // MARK: - Feishu Section

    private var feishuSection: some View {
        groupSection(String(localized: "办公协作")) {
            if let feishuStatus {
                if feishuStatus.connected {
                    fullStatusRow(
                        title: String(localized: "飞书"),
                        rowAccessibilityID: "connectors.feishu",
                        icon: { PhoneFeishuBrandIcon(size: 36) },
                        trailing: {
                            statusPill(dot: MoMoPalette.liveDot, text: String(localized: "已连接"), textColor: MoMoPalette.muted)
                        },
                        onTap: { showingFeishuManage = true }
                    )
                } else {
                    splitActionRow(
                        title: String(localized: "飞书"),
                        subtitle: feishuStatus.lastError,
                        subtitleColor: MoMoPalette.failure,
                        rowAccessibilityID: "connectors.feishu",
                        actionTitle: String(localized: "连接"),
                        actionAccessibilityID: "connectors.feishu.connect",
                        icon: { PhoneFeishuBrandIcon(size: 36) },
                        onRowTap: { showingFeishuManage = true },
                        onActionTap: { showingFeishuManage = true }
                    )
                }
            } else {
                remoteStatusPlaceholderRow
            }
        } footer: {
            if let feishuNotice, !feishuNotice.isEmpty {
                Text(feishuNotice)
                    .font(.system(size: 12.5))
                    .foregroundStyle(MoMoPalette.muted)
                    .padding(.horizontal, 6)
                    .padding(.top, 9)
            }
        }
    }

    // MARK: - Actions

    private func triggerDeviceConnect(_ item: PhoneDeviceConnectorItem) {
        switch item {
        case .calendar, .reminders, .visits, .motion:
            guard let kind = item.sourceKind, let sources = remoteAgent.sources else { return }
            Task { await sources.enable(kind) }
        case .health:
            guard let health = remoteAgent.health else { return }
            Task { await health.enable() }
        case .telemetry:
            guard let telemetry = remoteAgent.deviceTelemetry else { return }
            Task { await telemetry.enable() }
        }
    }

    private func handleConnectTap(for provider: PhoneMailProvider) {
        emailError = nil
        if emailStatus?.hasApiKey != true {
            setupRequest = PhoneEmailKeySetupRequest(mode: .connect(provider), keyRejected: false)
        } else {
            Task { await startEmailOAuth(for: provider) }
        }
    }

    private func askMoMoForFeishu(reconnect: Bool) {
        guard let store = remoteAgent.store else {
            feishuNotice = String(localized: "MoMo 尚未连接，请稍后再试。")
            return
        }
        let prompt = reconnect
            ? String(localized: "帮我检查一下飞书连接器的状态和同步情况，如有问题请帮我修好，需要我授权时告诉我。")
            : String(localized: "帮我接入飞书连接器，只读同步我的飞书群聊消息和云文档。")
        do {
            try store.enqueueIndependentMessage(prompt)
            feishuNotice = String(localized: "已发送给 MoMo，返回聊天页即可继续完成飞书配置。")
            Task { await store.refresh(userInitiated: true) }
        } catch {
            feishuNotice = error.localizedDescription
        }
    }

    @MainActor
    private func refreshStatus() async {
        guard let client = dataClient else { return }
        loading = true
        defer { loading = false }
        do {
            let fresh = try await client.connectorsStatus()
            remoteAgent.updateConnectorsSnapshot(fresh)
            loadError = nil
        } catch let err as AgentClientError {
            loadError = err.connectorDisplayMessage
        } catch {
            loadError = error.localizedDescription
        }
    }

    @MainActor
    private func startEmailOAuth(for provider: PhoneMailProvider) async {
        guard let client = dataClient, busyProvider == nil else { return }
        busyProvider = provider
        emailError = nil
        defer { busyProvider = nil }
        do {
            let url = try await client.startEmailConnectorOAuth(provider: provider.rawValue, client: "ios")
            polling = true
            oauthSession = PhoneOAuthSessionURL(url: url)
        } catch let err as AgentClientError where err.isComposioKeyRejected {
            setupRequest = PhoneEmailKeySetupRequest(mode: .connect(provider), keyRejected: true)
            return
        } catch let err as AgentClientError {
            emailError = err.connectorDisplayMessage
            polling = false
        } catch {
            emailError = error.localizedDescription
            polling = false
        }
        await refreshStatus()
    }

    @MainActor
    private func checkPendingEmail(automatic: Bool) async {
        guard let client = dataClient, !checkingEmail else { return }
        checkingEmail = true
        if !automatic { emailError = nil }
        defer { checkingEmail = false }
        do {
            _ = try await client.checkEmailConnectorOAuth()
        } catch let err as AgentClientError where err.isComposioKeyRejected {
            polling = false
            if !automatic, let pendingMailProvider {
                setupRequest = PhoneEmailKeySetupRequest(mode: .connect(pendingMailProvider), keyRejected: true)
            }
        } catch let err as AgentClientError {
            if !automatic { emailError = err.connectorDisplayMessage }
            polling = false
        } catch {
            if !automatic { emailError = error.localizedDescription }
            polling = false
        }
        await refreshStatus()
    }

    private func setConnectorError(_ message: String, for connector: String) {
        if connector == "email" { emailError = message } else { loadError = message }
    }

    @MainActor
    private func syncConnector(_ connector: String) async {
        guard let client = dataClient, syncingConnector == nil else { return }
        syncingConnector = connector
        if connector == "email" { emailError = nil }
        defer { syncingConnector = nil }
        do {
            if let err = try await client.syncConnector(connector), !err.isEmpty {
                setConnectorError(err, for: connector)
            }
        } catch let err as AgentClientError {
            setConnectorError(err.connectorDisplayMessage, for: connector)
        } catch {
            setConnectorError(error.localizedDescription, for: connector)
        }
        await refreshStatus()
    }

    @MainActor
    private func disconnectConnector(_ connector: String) async {
        guard let client = dataClient else { return }
        if connector == "email" {
            busyProvider = activeMailProvider ?? pendingMailProvider ?? .gmail
            emailError = nil
            polling = false
        }
        defer {
            if connector == "email" { busyProvider = nil }
        }
        do {
            try await client.disconnectConnector(connector, clearData: false)
        } catch let err as AgentClientError {
            setConnectorError(err.connectorDisplayMessage, for: connector)
        } catch {
            setConnectorError(error.localizedDescription, for: connector)
        }
        await refreshStatus()
    }
}

private struct ConnectorRowPressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? MoMoPalette.hoverFill : Color.clear)
    }
}

private struct ConnectorActionButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(isEnabled ? (configuration.isPressed ? 0.45 : 1) : 0.4)
    }
}

private extension View {
    @ViewBuilder
    func optionalAccessibilityIdentifier(_ id: String?) -> some View {
        if let id {
            accessibilityIdentifier(id)
        } else {
            self
        }
    }
}

// MARK: - Shared Management Sheet Primitives

private struct ConnectorManageSheet<Icon: View, Content: View>: View {
    let title: String
    let scope: String
    var accessibilityID: String? = nil
    @ViewBuilder let icon: () -> Icon
    @ViewBuilder let content: () -> Content

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(alignment: .top, spacing: 12) {
                        icon()
                        Text(verbatim: scope)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
                .listRowBackground(MoMoPalette.sheetCard)

                content()
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(MoMoPalette.sheetBackdrop.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .optionalAccessibilityIdentifier(accessibilityID)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

private struct ConnectorAccountHeader: View {
    let accountLabel: String
    let summaryText: String
    let lastError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: accountLabel)
                .font(.body.weight(.medium))
                .textSelection(.enabled)
            HStack(spacing: 8) {
                Text("正常")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(MoMoPalette.success)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(MoMoPalette.successBackground, in: Capsule())

                Text(verbatim: summaryText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let lastError, !lastError.isEmpty {
                Text(verbatim: lastError)
                    .font(.caption)
                    .foregroundStyle(MoMoPalette.failure)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct ConnectorSyncActionButton: View {
    let title: LocalizedStringKey
    var systemImage: String? = nil
    let syncing: Bool
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                if let systemImage {
                    Label(title, systemImage: systemImage)
                } else {
                    Text(title)
                }
                Spacer()
                if syncing { ProgressView().controlSize(.small) }
            }
        }
        .disabled(syncing || disabled)
    }
}

// MARK: - Device Connector Native Bottom Management Sheet

private struct PhoneDeviceConnectorManageSheet: View {
    let item: PhoneDeviceConnectorItem
    let remoteAgent: PhoneRemoteAgent

    @Environment(\.openURL) private var openURL

    var body: some View {
        ConnectorManageSheet(
            title: item.title,
            scope: item.scope,
            accessibilityID: item.accessibilitySettingsID,
            icon: { PhoneDeviceConnectorIcon(item: item, size: 36) }
        ) {
            switch item {
            case .calendar, .reminders, .visits, .motion:
                if let kind = item.sourceKind, let sources = remoteAgent.sources {
                    phoneSourceSections(sources: sources, kind: kind)
                }
            case .health:
                if let health = remoteAgent.health {
                    healthSections(health: health)
                }
            case .telemetry:
                if let telemetry = remoteAgent.deviceTelemetry {
                    telemetrySections(telemetry: telemetry)
                }
            }
        }
    }

    @ViewBuilder
    private func phoneSourceSections(sources: PhoneSourcesSync, kind: PhoneSourceKind) -> some View {
        let preference = sources.preference(kind)
        let busy = sources.busy.contains(kind)
        let auth = sources.authorization(kind)

        syncToggleSection(
            isOn: preference.enabled,
            disabled: busy || (kind == .motion && auth == "unavailable" && !preference.enabled),
            accessibilityID: "source.\(kind.rawValue).enabled",
            onChange: { value in
                if value { await sources.enable(kind) }
                else { await sources.disable(kind) }
            }
        ) {
            VStack(alignment: .leading, spacing: 6) {
                if kind == .visits {
                    Text("开启后，若在 Apple Watch「录音信息」中同时启用「地点上下文与自动续录」，手表端记录的大致区域也会补充到你的时间轴与手账。")
                }
                if kind == .motion && auth == "unavailable" {
                    Text("此设备不支持运动与出行状态检测。")
                }
                Text("打开 App 时自动更新；关闭后清除 Mac 上的同步副本，已有聊天保留。")
            }
        }

        if !preference.enabled && !sources.canPromptAuthorization(kind) && auth == "needs_permission" {
            Section {
                Text(
                    kind == .visits
                        ? "系统定位权限已关闭，无法再次弹窗。请在系统设置中开启定位权限后返回打开开关。"
                        : "系统权限已关闭，请在系统设置中允许访问后返回打开开关。"
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)

                Button("打开系统设置") { openSystemSettings() }
                    .foregroundStyle(ConnectorChrome.actionBlue)
            }
            .listRowBackground(MoMoPalette.sheetCard)
        }

        if preference.enabled {
            Section {
                if let date = preference.lastSynced {
                    LabeledContent("上次同步") { Text(date, style: .relative) }
                }
                if sources.canPromptAuthorization(kind) {
                    Button(kind == .visits ? "请求定位权限" : "请求系统权限") {
                        Task { await sources.requestPermission(kind) }
                    }
                    .foregroundStyle(ConnectorChrome.actionBlue)
                    .disabled(busy)
                } else if auth == "needs_permission" {
                    Button("打开系统设置") { openSystemSettings() }
                        .foregroundStyle(ConnectorChrome.actionBlue)
                }
                if kind == .visits && auth == "foreground_only" {
                    if sources.canPromptBackgroundVisits() {
                        Button("允许后台记录到访") { sources.requestBackgroundVisits() }
                            .foregroundStyle(ConnectorChrome.actionBlue)
                    } else {
                        Button("在系统设置中改为「始终」以支持后台记录") { openSystemSettings() }
                            .foregroundStyle(ConnectorChrome.actionBlue)
                    }
                }
                ConnectorSyncActionButton(title: "立即同步", syncing: busy) {
                    Task { await sources.refresh(kind) }
                }
            }
            .listRowBackground(MoMoPalette.sheetCard)
        } else if preference.pending != nil {
            Section {
                ConnectorSyncActionButton(title: "重试移除 Mac 副本", syncing: busy) {
                    Task { await sources.refresh(kind) }
                }
            }
            .listRowBackground(MoMoPalette.sheetCard)
        }

        if let failure = sources.failures[kind], !failure.isEmpty {
            failureSection(failure)
        }
    }

    @ViewBuilder
    private func healthSections(health: PhoneHealthSync) -> some View {
        syncToggleSection(
            isOn: health.enabled,
            disabled: health.isSyncing || (!health.available && !health.enabled) || health.deletionPending,
            accessibilityID: "health.enabled",
            onChange: { enabled in
                if enabled { await health.enable() }
                else { await health.disable() }
            }
        ) {
            VStack(alignment: .leading, spacing: 6) {
                if !health.available {
                    Text("此设备不支持健康数据。")
                }
                Text("打开 App 时自动更新；关闭后清除 Mac 上的同步副本，已有聊天保留。")
            }
        }

        if health.enabled || health.deletionPending {
            Section {
                if health.enabled, let date = health.lastSynced {
                    LabeledContent("上次同步") { Text(date, style: .relative) }
                }
                if health.enabled && !health.deletionPending && health.available {
                    Button("补充授权睡眠、运动与体征数据") {
                        Task { await health.reauthorize() }
                    }
                    .disabled(health.isSyncing)
                    .accessibilityIdentifier("health.reauthorize")
                }
                ConnectorSyncActionButton(
                    title: health.deletionPending ? "重试移除 Mac 副本" : "立即同步",
                    syncing: health.isSyncing
                ) {
                    Task { await health.refresh() }
                }
            } footer: {
                if health.enabled && !health.hasReadableData {
                    Text("暂无可读数据。可在「健康」App 检查数据和授权。")
                }
            }
            .listRowBackground(MoMoPalette.sheetCard)
        }

        if let failure = health.failure, !failure.isEmpty {
            failureSection(failure, accessibilityID: "health.error")
        }
    }

    @ViewBuilder
    private func telemetrySections(telemetry: PhoneDeviceTelemetrySync) -> some View {
        syncToggleSection(
            isOn: telemetry.enabled,
            disabled: telemetry.isSyncing || telemetry.deletionPending,
            accessibilityID: "deviceTelemetry.enabled",
            onChange: { value in
                if value { await telemetry.enable() }
                else { await telemetry.disable() }
            }
        ) {
            Text("打开 App 或后台同步录音时自动更新；关闭后清除 Mac 上的同步副本，已有聊天保留。")
        }

        if telemetry.enabled || telemetry.deletionPending {
            Section {
                if telemetry.enabled, let date = telemetry.lastSynced {
                    LabeledContent("上次同步") { Text(date, style: .relative) }
                }
                ConnectorSyncActionButton(
                    title: telemetry.deletionPending ? "重试移除 Mac 副本" : "立即同步",
                    syncing: telemetry.isSyncing
                ) {
                    Task { await telemetry.refresh() }
                }
            }
            .listRowBackground(MoMoPalette.sheetCard)
        }

        if let failure = telemetry.failure, !failure.isEmpty {
            failureSection(failure, accessibilityID: "deviceTelemetry.error")
        }
    }

    private func syncToggleSection<Footer: View>(
        isOn: Bool,
        disabled: Bool,
        accessibilityID: String,
        onChange: @escaping (Bool) async -> Void,
        @ViewBuilder footer: () -> Footer
    ) -> some View {
        Section {
            Toggle("同步给 MoMo", isOn: Binding(
                get: { isOn },
                set: { value in Task { await onChange(value) } }
            ))
            .toggleStyle(.momoInkSwitch)
            .disabled(disabled)
            .accessibilityIdentifier(accessibilityID)
        } footer: {
            footer()
        }
        .listRowBackground(MoMoPalette.sheetCard)
    }

    private func failureSection(_ message: String, accessibilityID: String? = nil) -> some View {
        Section {
            Text(verbatim: message)
                .font(.footnote)
                .foregroundStyle(MoMoPalette.failure)
                .optionalAccessibilityIdentifier(accessibilityID)
        }
        .listRowBackground(MoMoPalette.sheetCard)
    }

    private func openSystemSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
    }
}

// MARK: - Two-Step In-Place Key & Connect Sheet (iOS)

private struct PhoneEmailConnectSetupSheet: View {
    private static let composioKeysURL = URL(string: "https://dashboard.composio.dev/~/project/settings/api-keys")!

    let client: AgentClient
    let request: PhoneEmailKeySetupRequest
    let onKeySaved: () async -> Void
    let onProceedAuthorize: (PhoneMailProvider) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @State private var apiKey = ""
    @State private var revealKey = false
    @State private var saving = false
    @State private var validationError: String?
    @State private var keyVerifiedForConnect = false
    @State private var safariKeyURL: PhoneOAuthSessionURL?
    @FocusState private var keyFocused: Bool

    private var trimmedKey: String {
        apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var sheetTitle: String {
        if let provider = request.targetProvider {
            return String(localized: "连接 \(provider.displayName)")
        }
        return String(localized: "更新 Composio 密钥")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if keyVerifiedForConnect, let provider = request.targetProvider {
                        readyToAuthorizeView(provider: provider)
                    } else {
                        enterKeyView
                    }
                }
                .padding(20)
            }
            .background(MoMoPalette.canvas.ignoresSafeArea())
            .navigationTitle(sheetTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(saving)
                }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
        .sheet(item: $safariKeyURL) { session in
            PhoneSafariAuthSheet(url: session.url)
                .ignoresSafeArea()
        }
        .onAppear {
            keyFocused = true
        }
    }

    private var enterKeyView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                if let provider = request.targetProvider {
                    PhoneEmailProviderIcon(provider: provider, size: 36)
                } else {
                    Image(systemName: "key.fill")
                        .font(.title3)
                        .foregroundStyle(MoMoPalette.ink)
                        .frame(width: 36, height: 36)
                        .background(MoMoPalette.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(request.keyRejected ? "需要更新 Composio API 密钥" : "配置 Composio 项目密钥")
                        .font(.headline)
                        .foregroundStyle(MoMoPalette.ink)
                    Text(
                        request.keyRejected
                            ? "Composio 不再接受已保存的密钥，请保存新的密钥以继续连接。"
                            : "密钥安全保存在你的 Mac 本地，用于管理邮箱只读授权。"
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Composio API 密钥")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(MoMoPalette.ink)
                    Spacer()
                    Button {
                        safariKeyURL = PhoneOAuthSessionURL(url: Self.composioKeysURL)
                    } label: {
                        HStack(spacing: 3) {
                            Text("获取密钥")
                            Image(systemName: "arrow.up.right")
                                .font(.caption2.weight(.semibold))
                        }
                        .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(ConnectorActionButtonStyle())
                    .foregroundStyle(ConnectorChrome.actionBlue)
                }

                HStack(spacing: 8) {
                    Group {
                        if revealKey {
                            TextField("粘贴 API 密钥", text: $apiKey)
                        } else {
                            SecureField("粘贴 API 密钥", text: $apiKey)
                        }
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(apiKey.isEmpty ? .body : .callout.monospaced())
                    .focused($keyFocused)
                    .submitLabel(.done)
                    .onSubmit {
                        if !trimmedKey.isEmpty && !saving {
                            Task { await submitKey() }
                        }
                    }
                    .onChange(of: apiKey) { _, _ in
                        if validationError != nil { validationError = nil }
                    }

                    Button {
                        revealKey.toggle()
                    } label: {
                        Image(systemName: revealKey ? "eye.slash" : "eye")
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 32, minHeight: 32)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(revealKey ? "隐藏 API 密钥" : "显示 API 密钥")
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(MoMoPalette.paper, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            validationError != nil ? MoMoPalette.failure.opacity(0.75) : MoMoPalette.borderDefault,
                            lineWidth: 0.75
                        )
                }

                HStack(spacing: 4) {
                    Text("创建密钥时请选择")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    permissionBadge("Read All")
                    Text("和")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    permissionBadge("Write All")
                    Text("。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let validationError {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.footnote)
                        Text(validationError)
                            .font(.footnote)
                    }
                    .foregroundStyle(MoMoPalette.failure)
                    .padding(.top, 2)
                }
            }

            Button {
                Task { await submitKey() }
            } label: {
                HStack(spacing: 8) {
                    if saving {
                        ProgressView().tint(MoMoPalette.canvas)
                    }
                    Text(saving ? "正在检查密钥…" : "保存密钥")
                        .font(.body.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(ClientPrimaryButton())
            .disabled(trimmedKey.isEmpty || saving)
        }
    }

    private func readyToAuthorizeView(provider: PhoneMailProvider) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                PhoneEmailProviderIcon(provider: provider, size: 40)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("连接 \(provider.displayName)")
                            .font(.headline)
                            .foregroundStyle(MoMoPalette.ink)
                        Label("密钥已验证", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(MoMoPalette.success)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(MoMoPalette.successBackground, in: Capsule())
                    }
                    Text("即将打开浏览器完成只读授权，批准后点左上角「完成」即可自动同步。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Button {
                dismiss()
                onProceedAuthorize(provider)
            } label: {
                Text("连接 \(provider.displayName)")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(ClientPrimaryButton())
        }
    }

    private func permissionBadge(_ title: String) -> some View {
        Text(verbatim: title)
            .font(.caption.weight(.medium))
            .foregroundStyle(MoMoPalette.ink)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(MoMoPalette.ink.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    @MainActor
    private func submitKey() async {
        guard !trimmedKey.isEmpty, !saving else { return }
        saving = true
        validationError = nil
        defer { saving = false }
        do {
            try await client.updateEmailConnectorKey(trimmedKey)
            apiKey = ""
            revealKey = false
            await onKeySaved()
            if request.targetProvider != nil {
                withAnimation(reducedMotion ? nil : .easeInOut(duration: 0.2)) {
                    keyVerifiedForConnect = true
                }
            } else {
                dismiss()
            }
        } catch let err as AgentClientError {
            validationError = err.connectorDisplayMessage
        } catch {
            validationError = error.localizedDescription
        }
    }
}

// MARK: - Feishu & Email Account Manage Sheets

private struct PhoneFeishuManageSheet: View {
    let status: ConnectorsStatusSnapshot.FeishuStatus?
    let syncing: Bool
    let canAskMoMo: Bool
    let notice: String?
    let onAskMoMo: (Bool) -> Void
    let onSync: () -> Void
    let onRequestDisconnect: () -> Void

    var body: some View {
        ConnectorManageSheet(
            title: String(localized: "飞书"),
            scope: String(localized: "只读同步飞书群聊消息与云文档，帮助 MoMo 整理记忆与主动提醒。"),
            icon: { PhoneFeishuBrandIcon(size: 36) }
        ) {
            if let fs = status, fs.connected {
                Section("已连接账号") {
                    ConnectorAccountHeader(
                        accountLabel: fs.accountLabel.isEmpty ? (fs.appId.isEmpty ? String(localized: "飞书") : fs.appId) : fs.accountLabel,
                        summaryText: ConnectorChrome.syncSummary(
                            countText: String(localized: "\(fs.itemCount) 条"),
                            lastSynced: fs.lastSynced
                        ),
                        lastError: fs.lastError
                    )

                    ConnectorSyncActionButton(title: "立即同步", systemImage: "arrow.clockwise", syncing: syncing, action: onSync)

                    Button { onAskMoMo(true) } label: {
                        Label("让 MoMo 排查", systemImage: "sparkles")
                    }
                    .disabled(!canAskMoMo)

                    Button(role: .destructive, action: onRequestDisconnect) {
                        Label("断开连接", systemImage: "trash")
                    }
                }
                .listRowBackground(MoMoPalette.sheetCard)
            } else {
                Section {
                    Button { onAskMoMo(false) } label: {
                        Text("让 MoMo 帮我配置")
                            .font(.body.weight(.medium))
                            .foregroundStyle(ConnectorChrome.actionBlue)
                    }
                    .disabled(!canAskMoMo)
                } footer: {
                    Text("飞书个人 OAuth 回调运行在 Mac 本机，交给 MoMo 对话引导或在 Mac「设置 → 连接器」手动配置均可。")
                }
                .listRowBackground(MoMoPalette.sheetCard)
            }

            if let notice, !notice.isEmpty {
                Section {
                    Text(verbatim: notice)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .listRowBackground(MoMoPalette.sheetCard)
            }
        }
    }
}

private struct PhoneEmailManageSheet: View {
    let provider: PhoneMailProvider
    let status: ConnectorsStatusSnapshot.EmailStatus?
    let syncing: Bool
    let checking: Bool
    let busy: Bool
    let onConnect: () -> Void
    let onResumeAuthorize: () -> Void
    let onCheckConnection: () -> Void
    let onSync: () -> Void
    let onReplaceKey: () -> Void
    let onCancelPending: () -> Void
    let onRequestDisconnect: () -> Void

    private var isConnectedHere: Bool {
        status?.connected == true && status?.provider == provider.rawValue
    }

    private var isPendingHere: Bool {
        status?.pending == true && status?.connected != true && status?.provider == provider.rawValue
    }

    private var otherConnected: PhoneMailProvider? {
        guard status?.connected == true, let raw = status?.provider, raw != provider.rawValue else { return nil }
        return PhoneMailProvider(rawValue: raw)
    }

    var body: some View {
        ConnectorManageSheet(
            title: provider.displayName,
            scope: provider.capabilitySummary,
            icon: { PhoneEmailProviderIcon(provider: provider, size: 36) }
        ) {
            if isConnectedHere, let status {
                Section("已连接账号") {
                    ConnectorAccountHeader(
                        accountLabel: status.accountLabel.isEmpty ? provider.displayName : status.accountLabel,
                        summaryText: ConnectorChrome.syncSummary(
                            countText: String(localized: "\(status.itemCount) 封邮件"),
                            lastSynced: status.lastSynced
                        ),
                        lastError: status.lastError
                    )

                    ConnectorSyncActionButton(
                        title: "立即同步",
                        systemImage: "arrow.clockwise",
                        syncing: syncing,
                        disabled: busy,
                        action: onSync
                    )

                    Button(role: .destructive, action: onRequestDisconnect) {
                        Label("断开连接", systemImage: "trash")
                    }
                    .disabled(busy)
                }
                .listRowBackground(MoMoPalette.sheetCard)
            } else if isPendingHere {
                Section("授权进行中") {
                    Text("请在浏览器中批准只读权限，完成后回到应用即可自动生效。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    Button(action: onResumeAuthorize) {
                        Label("打开授权页", systemImage: "safari")
                            .foregroundStyle(ConnectorChrome.actionBlue)
                    }
                    .disabled(busy)

                    ConnectorSyncActionButton(
                        title: "重新检查",
                        systemImage: "arrow.clockwise",
                        syncing: checking,
                        disabled: busy,
                        action: onCheckConnection
                    )

                    Button("取消授权", role: .destructive, action: onCancelPending)
                        .disabled(busy)
                }
                .listRowBackground(MoMoPalette.sheetCard)
            } else if let other = otherConnected {
                let label = (status?.accountLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                Section {
                    Text(
                        label.isEmpty
                            ? "当前已连接 \(other.displayName)。如需切换到 \(provider.displayName)，请先断开当前邮箱连接。"
                            : "当前已连接 \(other.displayName)（\(label)）。如需切换到 \(provider.displayName)，请先断开当前邮箱连接。"
                    )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
                .listRowBackground(MoMoPalette.sheetCard)
            } else {
                Section {
                    Button(action: onConnect) {
                        Text("连接 \(provider.displayName)")
                            .font(.body.weight(.medium))
                            .foregroundStyle(ConnectorChrome.actionBlue)
                    }
                    .disabled(busy)
                }
                .listRowBackground(MoMoPalette.sheetCard)
            }

            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Composio API 密钥")
                            .font(.body)
                        Text(status?.hasApiKey == true ? "已配置项目密钥" : "首次连接邮箱时配置")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(status?.hasApiKey == true ? "更换密钥" : "配置密钥", action: onReplaceKey)
                        .buttonStyle(ConnectorActionButtonStyle())
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(ConnectorChrome.actionBlue)
                }
            }
            .listRowBackground(MoMoPalette.sheetCard)
        }
    }
}

// MARK: - In-App SFSafariViewController Sheet for OAuth & Key Creation

private struct PhoneSafariAuthSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let config = SFSafariViewController.Configuration()
        config.entersReaderIfAvailable = false
        let vc = SFSafariViewController(url: url, configuration: config)
        vc.dismissButtonStyle = .done
        return vc
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

// MARK: - Native App Icons (Device 6 + Gmail / Outlook / Feishu)

private struct ConnectorIconTile<Background: ShapeStyle, Content: View>: View {
    let size: CGFloat
    let background: Background
    @ViewBuilder let content: () -> Content
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let radius = size * 0.25
        ZStack {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(background)
                .overlay {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(
                            colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.07),
                            lineWidth: 0.5
                        )
                }
            content()
        }
        .frame(width: size, height: size)
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.32 : 0.08), radius: 1.5, x: 0, y: 1)
        .accessibilityHidden(true)
    }
}

private struct PhoneDeviceConnectorIcon: View {
    let item: PhoneDeviceConnectorItem
    var size: CGFloat = 36

    var body: some View {
        switch item {
        case .calendar:
            ConnectorIconTile(size: size, background: Color.white) {
                VStack(spacing: -1) {
                    Text(Date.now.formatted(.dateTime.weekday(.abbreviated)))
                        .font(.system(size: size * 0.22, weight: .bold))
                        .foregroundStyle(Color(red: 1.0, green: 0.23, blue: 0.19))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text(verbatim: "\(Calendar.current.component(.day, from: .now))")
                        .font(.system(size: size * 0.50, weight: .medium))
                        .foregroundStyle(Color(red: 0.11, green: 0.11, blue: 0.12))
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .padding(.horizontal, 2)
            }

        case .reminders:
            ConnectorIconTile(size: size, background: Color.white) {
                VStack(spacing: size * 0.11) {
                    reminderLine(color: Color(red: 0.0, green: 0.48, blue: 1.0))
                    reminderLine(color: Color(red: 1.0, green: 0.23, blue: 0.19))
                    reminderLine(color: Color(red: 1.0, green: 0.58, blue: 0.0))
                }
                .padding(.horizontal, size * 0.18)
            }

        case .health:
            ConnectorIconTile(size: size, background: Color.white) {
                Image(systemName: "heart.fill")
                    .font(.system(size: size * 0.48, weight: .semibold))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [
                                Color(red: 1.0, green: 0.37, blue: 0.49),
                                Color(red: 1.0, green: 0.18, blue: 0.33),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .offset(x: size * 0.06, y: -size * 0.04)
            }

        case .visits:
            ConnectorIconTile(
                size: size,
                background: LinearGradient(
                    colors: [Color(red: 0.26, green: 0.65, blue: 1.0), Color(red: 0.0, green: 0.48, blue: 1.0)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            ) {
                Image(systemName: "location.fill")
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(.white)
            }

        case .motion:
            ConnectorIconTile(
                size: size,
                background: LinearGradient(
                    colors: [Color(red: 0.30, green: 0.85, blue: 0.39), Color(red: 0.16, green: 0.71, blue: 0.27)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            ) {
                Image(systemName: "figure.walk")
                    .font(.system(size: size * 0.48, weight: .semibold))
                    .foregroundStyle(.white)
            }

        case .telemetry:
            ConnectorIconTile(
                size: size,
                background: LinearGradient(
                    colors: [Color(red: 0.23, green: 0.23, blue: 0.24), Color(red: 0.11, green: 0.11, blue: 0.12)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            ) {
                batteryGlyph
                    .frame(width: size * 0.62, height: size * 0.62)
            }
        }
    }

    private func reminderLine(color: Color) -> some View {
        HStack(spacing: size * 0.08) {
            Circle()
                .fill(color)
                .frame(width: size * 0.13, height: size * 0.13)
            Capsule()
                .fill(Color(red: 0.82, green: 0.82, blue: 0.84))
                .frame(height: size * 0.065)
        }
    }

    private var batteryGlyph: some View {
        Canvas { context, sz in
            let w = sz.width
            let h = sz.height
            let bodyRect = CGRect(x: w * 0.08, y: h * 0.28, width: w * 0.72, height: h * 0.44)
            context.stroke(
                Path(roundedRect: bodyRect, cornerRadius: h * 0.10),
                with: .color(Color.white.opacity(0.88)),
                style: StrokeStyle(lineWidth: max(1.3, w * 0.07))
            )
            let inset = max(2.0, w * 0.10)
            let fillRect = CGRect(
                x: bodyRect.minX + inset,
                y: bodyRect.minY + inset,
                width: (bodyRect.width - inset * 2) * 0.72,
                height: bodyRect.height - inset * 2
            )
            context.fill(
                Path(roundedRect: fillRect, cornerRadius: max(1.0, h * 0.04)),
                with: .color(Color(red: 0.20, green: 0.78, blue: 0.35))
            )
            var cap = Path()
            cap.move(to: CGPoint(x: w * 0.90, y: h * 0.40))
            cap.addLine(to: CGPoint(x: w * 0.90, y: h * 0.60))
            context.stroke(
                cap,
                with: .color(Color.white.opacity(0.72)),
                style: StrokeStyle(lineWidth: max(1.5, w * 0.08), lineCap: .round)
            )
        }
    }
}

private struct PhoneEmailProviderIcon: View {
    let provider: PhoneMailProvider
    var size: CGFloat = 36

    var body: some View {
        ConnectorIconTile(
            size: size,
            background: provider == .gmail ? Color.white : Color(red: 0.05, green: 0.44, blue: 0.85)
        ) {
            if provider == .gmail {
                gmailGlyph
                    .frame(width: size * 0.68, height: size * 0.52)
            } else {
                outlookGlyph
                    .frame(width: size * 0.66, height: size * 0.60)
            }
        }
    }

    private var gmailGlyph: some View {
        Canvas { context, sz in
            let w = sz.width
            let h = sz.height
            let strokeW = max(2.4, w * 0.16)

            let leftBar = Path(roundedRect: CGRect(x: 0, y: h * 0.14, width: strokeW, height: h * 0.86), cornerRadius: strokeW * 0.35)
            context.fill(leftBar, with: .color(Color(red: 0.26, green: 0.52, blue: 0.96)))

            let rightBar = Path(roundedRect: CGRect(x: w - strokeW, y: h * 0.14, width: strokeW, height: h * 0.86), cornerRadius: strokeW * 0.35)
            context.fill(rightBar, with: .color(Color(red: 0.20, green: 0.66, blue: 0.33)))

            var vFold = Path()
            vFold.move(to: CGPoint(x: strokeW * 0.45, y: strokeW * 0.45))
            vFold.addLine(to: CGPoint(x: w * 0.50, y: h * 0.56))
            vFold.addLine(to: CGPoint(x: w - strokeW * 0.45, y: strokeW * 0.45))
            context.stroke(
                vFold,
                with: .color(Color(red: 0.92, green: 0.26, blue: 0.21)),
                style: StrokeStyle(lineWidth: strokeW, lineCap: .round, lineJoin: .round)
            )

            var yellowCorner = Path()
            yellowCorner.move(to: CGPoint(x: w - strokeW * 0.45, y: strokeW * 0.45))
            yellowCorner.addLine(to: CGPoint(x: w - strokeW * 0.45, y: h * 0.34))
            context.stroke(
                yellowCorner,
                with: .color(Color(red: 0.98, green: 0.74, blue: 0.02)),
                style: StrokeStyle(lineWidth: strokeW, lineCap: .round)
            )

            var darkRedCorner = Path()
            darkRedCorner.move(to: CGPoint(x: strokeW * 0.45, y: strokeW * 0.45))
            darkRedCorner.addLine(to: CGPoint(x: strokeW * 0.45, y: h * 0.34))
            context.stroke(
                darkRedCorner,
                with: .color(Color(red: 0.77, green: 0.13, blue: 0.12)),
                style: StrokeStyle(lineWidth: strokeW, lineCap: .round)
            )
        }
    }

    private var outlookGlyph: some View {
        Canvas { context, sz in
            let w = sz.width
            let h = sz.height

            let envRect = CGRect(x: w * 0.24, y: h * 0.16, width: w * 0.76, height: h * 0.70)
            context.fill(
                Path(roundedRect: envRect, cornerRadius: max(2.0, w * 0.10)),
                with: .color(Color(red: 0.56, green: 0.85, blue: 1.00))
            )

            var flap = Path()
            flap.move(to: CGPoint(x: envRect.minX + 1, y: envRect.minY + 1))
            flap.addLine(to: CGPoint(x: envRect.midX, y: envRect.midY + h * 0.06))
            flap.addLine(to: CGPoint(x: envRect.maxX - 1, y: envRect.minY + 1))
            context.stroke(
                flap,
                with: .color(Color(red: 0.06, green: 0.45, blue: 0.86)),
                style: StrokeStyle(lineWidth: max(1.3, w * 0.08), lineCap: .round, lineJoin: .round)
            )

            let badgeRect = CGRect(x: 0, y: h * 0.22, width: w * 0.54, height: h * 0.58)
            context.fill(
                Path(roundedRect: badgeRect, cornerRadius: max(2.0, w * 0.10)),
                with: .color(Color(red: 0.01, green: 0.34, blue: 0.70))
            )

            let oRect = badgeRect.insetBy(dx: badgeRect.width * 0.24, dy: badgeRect.height * 0.22)
            context.stroke(
                Path(ellipseIn: oRect),
                with: .color(.white),
                style: StrokeStyle(lineWidth: max(1.6, w * 0.10))
            )
        }
    }
}

private struct PhoneFeishuBrandIcon: View {
    var size: CGFloat = 36

    var body: some View {
        ConnectorIconTile(size: size, background: Color.white) {
            Canvas { context, sz in
                let w = sz.width
                let h = sz.height

                var upper = Path()
                upper.move(to: CGPoint(x: w * 0.20, y: h * 0.22))
                upper.addLine(to: CGPoint(x: w * 0.80, y: h * 0.45))
                upper.addLine(to: CGPoint(x: w * 0.48, y: h * 0.62))
                upper.addLine(to: CGPoint(x: w * 0.20, y: h * 0.48))
                upper.closeSubpath()
                context.fill(
                    upper,
                    with: .linearGradient(
                        Gradient(colors: [
                            Color(red: 0.00, green: 0.84, blue: 0.73),
                            Color(red: 0.00, green: 0.75, blue: 0.67),
                        ]),
                        startPoint: CGPoint(x: w * 0.2, y: h * 0.2),
                        endPoint: CGPoint(x: w * 0.8, y: h * 0.5)
                    )
                )

                var lower = Path()
                lower.move(to: CGPoint(x: w * 0.20, y: h * 0.48))
                lower.addLine(to: CGPoint(x: w * 0.82, y: h * 0.52))
                lower.addLine(to: CGPoint(x: w * 0.36, y: h * 0.80))
                lower.addLine(to: CGPoint(x: w * 0.20, y: h * 0.68))
                lower.closeSubpath()
                context.fill(
                    lower,
                    with: .linearGradient(
                        Gradient(colors: [
                            Color(red: 0.20, green: 0.44, blue: 1.00),
                            Color(red: 0.08, green: 0.34, blue: 0.94),
                        ]),
                        startPoint: CGPoint(x: w * 0.2, y: h * 0.5),
                        endPoint: CGPoint(x: w * 0.8, y: h * 0.8)
                    )
                )

                var fold = Path()
                fold.move(to: CGPoint(x: w * 0.20, y: h * 0.48))
                fold.addLine(to: CGPoint(x: w * 0.56, y: h * 0.50))
                fold.addLine(to: CGPoint(x: w * 0.44, y: h * 0.61))
                fold.closeSubpath()
                context.fill(fold, with: .color(Color(red: 0.07, green: 0.24, blue: 0.61)))
            }
            .frame(width: size * 0.84, height: size * 0.84)
        }
    }
}

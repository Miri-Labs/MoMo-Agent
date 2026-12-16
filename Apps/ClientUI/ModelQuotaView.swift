import SwiftUI
import MoMoAgentClient

/// Shared provider quota & balance display used in both Mac Settings and iPhone Settings.
struct ModelQuotaCardView: View {
    let snapshot: ModelQuotaSnapshot?
    let loading: Bool
    let errorMessage: String?
    let onRefresh: () -> Void

    init(
        snapshot: ModelQuotaSnapshot?,
        loading: Bool,
        errorMessage: String? = nil,
        onRefresh: @escaping () -> Void
    ) {
        self.snapshot = snapshot
        self.loading = loading
        self.errorMessage = errorMessage
        self.onRefresh = onRefresh
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerRow
            contentBody
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("model.quota.card")
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 8) {
            if let snapshot, !snapshot.displayProviderLabel.isEmpty {
                Text(verbatim: snapshot.displayProviderLabel)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                if !snapshot.planType.isEmpty {
                    Text(verbatim: snapshot.planType)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(MoMoPalette.hoverFill))
                }
            } else {
                Text("模型额度")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
            }

            Spacer(minLength: 8)

            if let date = snapshot?.fetchedDate, snapshot?.status == "ok" {
                Text("更新于 \(date, format: .dateTime.hour().minute())")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            Button(action: onRefresh) {
                if loading {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 16, height: 16)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .disabled(loading)
            .accessibilityLabel("刷新额度")
            .accessibilityIdentifier("model.quota.refresh")
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        if let errorMessage, !errorMessage.isEmpty, snapshot == nil {
            errorRow(errorMessage)
        } else if loading && snapshot == nil {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在获取额度…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
        } else if let snapshot {
            if !snapshot.supported {
                Text("当前自定义接口暂不支持自动查询远程额度（支持 Codex、Claude、Antigravity、MiniMax、DeepSeek、智谱 GLM、Kimi）。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("model.quota.unsupported")
            } else if snapshot.status == "error" && !snapshot.hasDisplayContent {
                errorRow(snapshot.error.isEmpty ? "暂时无法获取额度信息，请稍后重试。" : snapshot.error)
            } else if snapshot.status == "unavailable" && !snapshot.hasDisplayContent {
                Text(verbatim: snapshot.error.isEmpty ? "当前账号暂未返回可用额度信息。" : snapshot.error)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("model.quota.unavailable")
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    if !snapshot.buckets.isEmpty {
                        let distinctGroups = Set(snapshot.buckets.map(\.group).filter { !$0.isEmpty })
                        let showGroupPrefix = distinctGroups.count > 1
                        ForEach(snapshot.buckets) { bucket in
                            ModelQuotaBucketRow(bucket: bucket, showGroupPrefix: showGroupPrefix)
                        }
                    }

                    if !snapshot.balanceText.isEmpty {
                        HStack(spacing: 8) {
                            Text(verbatim: snapshot.balanceText)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(snapshot.exhausted ? MoMoPalette.failure : .primary)
                                .monospacedDigit()
                            Spacer(minLength: 0)
                            if snapshot.exhausted {
                                Text("余额不足")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(MoMoPalette.failure)
                            }
                        }
                        .accessibilityIdentifier("model.quota.balance")
                    } else if snapshot.buckets.isEmpty && !snapshot.summary.isEmpty {
                        Text(verbatim: snapshot.summary)
                            .font(.system(size: 13))
                            .foregroundStyle(snapshot.exhausted ? MoMoPalette.failure : .secondary)
                    }

                    if let errorMessage, !errorMessage.isEmpty {
                        Text(verbatim: errorMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } else {
            Text("点击右上角刷新按钮查看当前模型额度。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func errorRow(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("重试", action: onRefresh)
                .font(.footnote.weight(.medium))
                .disabled(loading)
        }
        .accessibilityIdentifier("model.quota.error")
    }
}

private struct ModelQuotaBucketRow: View {
    let bucket: ModelQuotaBucket
    let showGroupPrefix: Bool

    init(bucket: ModelQuotaBucket, showGroupPrefix: Bool) {
        self.bucket = bucket
        self.showGroupPrefix = showGroupPrefix
    }

    private var titleText: String {
        if showGroupPrefix, !bucket.group.isEmpty,
           !bucket.name.localizedCaseInsensitiveContains(bucket.group) {
            return "\(bucket.group) · \(bucket.name)"
        }
        return bucket.name.isEmpty ? bucket.window : bucket.name
    }

    private var barFraction: Double {
        max(0, min(1, Double(bucket.usedPercent) / 100.0))
    }

    private var barColor: Color {
        if bucket.usedPercent >= 95 || bucket.remainingPercent == 0 {
            return MoMoPalette.failure
        }
        if bucket.usedPercent >= 80 {
            return .orange
        }
        return MoMoPalette.ink.opacity(0.78)
    }

    private var statusColor: Color {
        if bucket.usedPercent >= 95 || bucket.remainingPercent == 0 {
            return MoMoPalette.failure
        }
        if bucket.usedPercent >= 80 {
            return .orange
        }
        return .secondary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: titleText)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text("已用 \(bucket.usedPercent)%")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(statusColor)
                    .monospacedDigit()
            }

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(MoMoPalette.ink.opacity(0.09))
                    if barFraction > 0 {
                        Capsule(style: .continuous)
                            .fill(barColor)
                            .frame(width: max(4, proxy.size.width * barFraction))
                    }
                }
            }
            .frame(height: 6)
            .accessibilityHidden(true)

            if let countdown = bucket.formattedResetCountdown() {
                Text(verbatim: countdown)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("model.quota.bucket.\(bucket.id)")
    }
}

/// Standalone remote-fetched quota screen for iPhone Settings (loaded on demand, non-blocking).
struct RemoteModelQuotaView: View {
    let store: RemoteTaskStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var snapshot: ModelQuotaSnapshot?
    @State private var loading = false
    @State private var errorMessage: String?

    init(store: RemoteTaskStore) {
        self.store = store
    }

    var body: some View {
        Form {
            Section {
                ModelQuotaCardView(
                    snapshot: snapshot,
                    loading: loading,
                    errorMessage: errorMessage,
                    onRefresh: { Task { await load(refresh: true) } }
                )
                .padding(.vertical, 4)
            } footer: {
                Text("实时查询 Mac 当前所选模型服务商的官方配额或余额接口，仅使用本机已保存的登录凭据。")
            }
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
        .navigationTitle("模型额度")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .refreshable {
            await load(refresh: true)
        }
        .task(id: ObjectIdentifier(store)) {
            await load(refresh: false)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await load(refresh: false) }
            }
        }
    }

    @MainActor
    private func load(refresh: Bool) async {
        guard !loading else { return }
        loading = true
        errorMessage = nil
        defer { loading = false }
        do {
            snapshot = try await store.fetchModelQuota(refresh: refresh)
        } catch {
            if error is CancellationError { return }
            if case AgentClientError.http(status: 404, code: _, message: _, retryAfter: _) = error {
                errorMessage = String(localized: "请更新 Mac 上的 MoMo 以查看模型额度。")
            } else {
                errorMessage = error.localizedDescription
            }
        }
    }
}

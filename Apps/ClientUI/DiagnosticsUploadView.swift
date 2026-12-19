import SwiftUI
import MoMoAgentClient
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Shared privacy-safe diagnostics upload & export controls used in both Mac Settings and iPhone Settings.
struct DiagnosticsUploadSection: View {
    let canUpload: Bool
    let unavailableHint: String?
    let descriptionText: String
    let pendingUpload: PendingDiagnosticsUpload?
    let externalResult: DiagnosticsUploadResult?
    let onSubmit: @MainActor (String) async throws -> DualDiagnosticsUploadOutcome
    let onRetryPending: (@MainActor () async throws -> DualDiagnosticsUploadOutcome?)?
    let onCancelPending: (@MainActor () -> Void)?
    let onExport: (@MainActor (String) async throws -> DiagnosticsExportResult)?

    @State private var note = ""
    @State private var uploading = false
    @State private var retryingPending = false
    @State private var exporting = false
    @State private var uploadResult: DiagnosticsUploadResult?
    @State private var suppressedExternalBundleID: String?
    @State private var exportResult: DiagnosticsExportResult?
    @State private var errorMessage: String?
    @State private var copied = false

    init(
        canUpload: Bool = true,
        unavailableHint: String? = nil,
        descriptionText: String = String(localized: "遇到响应超时、无法连接或异常报错时，可一键上传脱敏后的诊断日志压缩包，并将返回的诊断码发给开发者定位。"),
        onUpload: @escaping @MainActor (String) async throws -> DiagnosticsUploadResult,
        onExport: (@MainActor (String) async throws -> DiagnosticsExportResult)? = nil
    ) {
        self.canUpload = canUpload
        self.unavailableHint = unavailableHint
        self.descriptionText = descriptionText
        self.pendingUpload = nil
        self.externalResult = nil
        self.onSubmit = { note in
            .uploaded(try await onUpload(note))
        }
        self.onRetryPending = nil
        self.onCancelPending = nil
        self.onExport = onExport
    }

    init(
        canUpload: Bool = true,
        unavailableHint: String? = nil,
        descriptionText: String,
        pendingUpload: PendingDiagnosticsUpload?,
        externalResult: DiagnosticsUploadResult?,
        onSubmit: @escaping @MainActor (String) async throws -> DualDiagnosticsUploadOutcome,
        onRetryPending: (@MainActor () async throws -> DualDiagnosticsUploadOutcome?)? = nil,
        onCancelPending: (@MainActor () -> Void)? = nil,
        onExport: (@MainActor (String) async throws -> DiagnosticsExportResult)? = nil
    ) {
        self.canUpload = canUpload
        self.unavailableHint = unavailableHint
        self.descriptionText = descriptionText
        self.pendingUpload = pendingUpload
        self.externalResult = externalResult
        self.onSubmit = onSubmit
        self.onRetryPending = onRetryPending
        self.onCancelPending = onCancelPending
        self.onExport = onExport
    }

    private var displayedResult: DiagnosticsUploadResult? {
        if pendingUpload != nil { return nil }
        if let errorMessage, !errorMessage.isEmpty { return nil }
        if let external = externalResult, external.bundleID != suppressedExternalBundleID {
            return external
        }
        return uploadResult
    }

    private var isBusy: Bool {
        uploading || retryingPending || exporting
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(descriptionText)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextField("可选：简单描述遇到的问题（例如：发消息一直超时）", text: $note)
                .textFieldStyle(.roundedBorder)
                .disabled(isBusy || !canUpload)
                .accessibilityIdentifier("diagnostics.note")

            HStack(spacing: 10) {
                uploadButton

                if onExport != nil {
                    Button {
                        Task { await triggerExport() }
                    } label: {
                        HStack(spacing: 6) {
                            if exporting {
                                ProgressView().controlSize(.small)
                            }
                            Text(exporting ? "导出中…" : "导出本地 ZIP")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(isBusy)
                    .accessibilityIdentifier("diagnostics.export")
                }
            }

            if !canUpload, let hint = unavailableHint, !hint.isEmpty {
                Text(hint)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let pending = pendingUpload {
                pendingUploadCard(pending)
            }

            if let result = displayedResult {
                uploadSuccessCard(result)
            }

            if let exported = exportResult {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.secondary)
                    Text("已导出 \(exported.filename)（\(exported.formattedSize)，共 \(exported.includedFiles.count) 个文件）")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("diagnostics.export.success")
            }

            if let errorMessage, !errorMessage.isEmpty {
                Text(verbatim: errorMessage)
                    .font(.footnote)
                    .foregroundStyle(MoMoPalette.failure)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("diagnostics.error")
            }

            Text("隐私保护：仅上传脱敏后的运行日志、错误统计与任务元数据；不包含聊天正文、录音转写、记忆内容与任何密钥，14 天后自动清除。")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
        .onChange(of: externalResult?.bundleID) { _, newBundleID in
            if let newBundleID, newBundleID != suppressedExternalBundleID {
                suppressedExternalBundleID = nil
                if uploadResult?.bundleID != newBundleID {
                    uploadResult = nil
                    errorMessage = nil
                    copied = false
                }
            }
        }
    }

    @ViewBuilder
    private var uploadButton: some View {
        #if os(iOS)
        // iOS inherits `.tint(MoMoPalette.ink)` and `.foregroundStyle(MoMoPalette.ink)` from
        // `.phonePageSurface()`, which makes `.borderedProminent` draw ink-on-ink in both Light
        // and Dark Mode. Use `ClientPrimaryButton` so fill, label, and spinner stay high-contrast.
        Button {
            Task { await triggerUpload() }
        } label: {
            HStack(spacing: 6) {
                if !uploading {
                    Image(systemName: "icloud.and.arrow.up")
                }
                Text(uploading ? "正在打包双端日志…" : "一键上传诊断日志")
            }
        }
        .buttonStyle(ClientPrimaryButton(isLoading: uploading, fillsWidth: onExport == nil))
        .disabled(!canUpload || isBusy)
        .accessibilityIdentifier("diagnostics.upload")
        #else
        Button {
            Task { await triggerUpload() }
        } label: {
            HStack(spacing: 6) {
                if uploading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "icloud.and.arrow.up")
                }
                Text(uploading ? "正在打包上传…" : "一键上传诊断日志")
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!canUpload || isBusy)
        .accessibilityIdentifier("diagnostics.upload")
        #endif
    }

    @ViewBuilder
    private func pendingUploadCard(_ pending: PendingDiagnosticsUpload) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                    .foregroundStyle(.orange)
                Text("等待连上 Mac 合并上传")
                    .font(.subheadline.weight(.semibold))
            }

            Text("排查问题需要同时打包手机端与 Mac 端日志。已暂存手机端快照（\(Self.shortTimestamp(pending.createdAt))），连上 Mac 后会自动合并上传并生成诊断码。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !pending.lastFailureMessage.isEmpty {
                Text("上次原因：\(pending.lastFailureMessage)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                if onRetryPending != nil {
                    Button {
                        Task { await triggerRetryPending() }
                    } label: {
                        HStack(spacing: 6) {
                            if retryingPending {
                                ProgressView().controlSize(.small)
                            }
                            Text(retryingPending ? "正在重试…" : "立即重试")
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(isBusy)
                    .accessibilityIdentifier("diagnostics.pending.retry")
                }

                if let onCancelPending {
                    Button(role: .destructive) {
                        errorMessage = nil
                        uploadResult = nil
                        suppressedExternalBundleID = externalResult?.bundleID
                        onCancelPending()
                    } label: {
                        Text("取消排队")
                    }
                    .buttonStyle(.bordered)
                    .disabled(isBusy)
                    .accessibilityIdentifier("diagnostics.pending.cancel")
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(MoMoPalette.hoverFill)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("diagnostics.upload.pending")
    }

    @ViewBuilder
    private func uploadSuccessCard(_ result: DiagnosticsUploadResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(result.includesBothPhoneAndMac ? "双端上传成功 · 诊断码" : "上传成功 · 诊断码")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(verbatim: result.bundleID)
                        .font(.system(.title3, design: .monospaced).weight(.semibold))
                        .accessibilityIdentifier("diagnostics.bundleID")
                }
                Spacer(minLength: 8)
                Button {
                    copyBundleID(result.bundleID)
                } label: {
                    Label(copied ? "已复制" : "复制诊断码", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("diagnostics.copyID")
            }

            Text(
                result.includesBothPhoneAndMac
                    ? "已合并上传手机端 + Mac 端诊断日志（\(result.formattedSize)，共 \(result.includedFiles.count) 个脱敏文件），请将上方诊断码发给开发者排查。"
                    : "已上传 \(result.formattedSize)（\(result.includedFiles.count) 个脱敏文件），请将上方诊断码发给开发者排查。"
            )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(MoMoPalette.hoverFill)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("diagnostics.upload.success")
    }

    private func handleUploadOutcome(_ outcome: DualDiagnosticsUploadOutcome) {
        switch outcome {
        case .uploaded(let result):
            uploadResult = result
            suppressedExternalBundleID = nil
            copyBundleID(result.bundleID)
        case .queuedWaitingForMac:
            uploadResult = nil
            suppressedExternalBundleID = externalResult?.bundleID
        }
    }

    private func triggerUpload() async {
        guard !isBusy else { return }
        uploading = true
        uploadResult = nil
        suppressedExternalBundleID = externalResult?.bundleID
        errorMessage = nil
        copied = false
        defer { uploading = false }
        do {
            let outcome = try await onSubmit(note)
            handleUploadOutcome(outcome)
        } catch where Task.isCancelled && AgentTransportFailure.isCancelled(error) {
        } catch {
            errorMessage = Self.readableError(error)
        }
    }

    private func triggerRetryPending() async {
        guard let onRetryPending, !isBusy else { return }
        retryingPending = true
        uploadResult = nil
        suppressedExternalBundleID = externalResult?.bundleID
        errorMessage = nil
        copied = false
        defer { retryingPending = false }
        do {
            if let outcome = try await onRetryPending() {
                handleUploadOutcome(outcome)
            }
        } catch where Task.isCancelled && AgentTransportFailure.isCancelled(error) {
        } catch {
            errorMessage = Self.readableError(error)
        }
    }

    private func triggerExport() async {
        guard let onExport, !isBusy else { return }
        exporting = true
        errorMessage = nil
        defer { exporting = false }
        do {
            exportResult = try await onExport(note)
        } catch where Task.isCancelled && AgentTransportFailure.isCancelled(error) {
        } catch {
            errorMessage = Self.readableError(error)
        }
    }

    private func copyBundleID(_ bundleID: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(bundleID, forType: .string)
        #elseif os(iOS)
        UIPasteboard.general.string = bundleID
        #endif
        copied = true
    }

    @MainActor
    private static let shortTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    @MainActor
    private static func shortTimestamp(_ date: Date) -> String {
        shortTimestampFormatter.string(from: date)
    }

    private static func readableError(_ error: Error) -> String {
        DiagnosticsUploadErrorFormatting.message(for: error)
    }
}

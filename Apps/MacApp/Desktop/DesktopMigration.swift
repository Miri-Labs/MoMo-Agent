import AppKit
import Darwin
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum DesktopMigrationSheet: Identifiable, Equatable {
    case export
    case importArchive(URL)

    var id: String {
        switch self {
        case .export: "export"
        case .importArchive(let url): "import:" + url.path
        }
    }
}

struct DesktopMigrationEstimate: Decodable, Sendable, Equatable {
    let coreBytes: Int64
    let audioBytes: Int64
    let modelsBytes: Int64

    enum CodingKeys: String, CodingKey {
        case coreBytes = "core_bytes"
        case audioBytes = "audio_bytes"
        case modelsBytes = "models_bytes"
    }
}

struct DesktopMigrationManifest: Decodable, Sendable, Equatable {
    let exportedAt: String
    let modelProvider: String
    let modelName: String
    let includeAudio: Bool
    let includeModels: Bool
    let estimatedFiles: Int
    let archiveBytes: Int64

    enum CodingKeys: String, CodingKey {
        case exportedAt = "exported_at"
        case modelProvider = "model_provider"
        case modelName = "model_name"
        case includeAudio = "include_audio"
        case includeModels = "include_models"
        case estimatedFiles = "estimated_files"
        case archiveBytes = "archive_bytes"
    }
}

struct DesktopMigrationProgress: Decodable, Sendable, Equatable {
    let phase: String
    let completedBytes: Int64
    let totalBytes: Int64
    let completedFiles: Int
    let totalFiles: Int

    enum CodingKeys: String, CodingKey {
        case phase
        case completedBytes = "completed_bytes"
        case totalBytes = "total_bytes"
        case completedFiles = "completed_files"
        case totalFiles = "total_files"
    }

    var fraction: Double? {
        guard totalBytes > 0 else { return nil }
        return min(1.0, max(0.0, Double(completedBytes) / Double(totalBytes)))
    }

    var localizedPhase: String {
        switch phase {
        case "scanning": String(localized: "正在扫描本地数据…")
        case "exporting": String(localized: "正在打包迁移数据…")
        case "finalizing": String(localized: "正在写入完整性校验…")
        case "validating": String(localized: "正在校验迁移包…")
        case "extracting": String(localized: "正在解压并核对数据…")
        case "relocating": String(localized: "正在修复路径与权限…")
        case "done": String(localized: "即将完成…")
        default: String(localized: "正在处理数据…")
        }
    }
}

struct DesktopMigrationExportResult: Decodable, Sendable, Equatable {
    let path: String
    let archiveBytes: Int64
    let fileCount: Int

    enum CodingKeys: String, CodingKey {
        case path
        case archiveBytes = "archive_bytes"
        case fileCount = "file_count"
    }
}

struct DesktopMigrationImportResult: Decodable, Sendable, Equatable {
    let restoredFiles: Int
    let restoredBytes: Int64
    let backupPath: String?
    let modelProvider: String
    let dayStartHour: Int?
    let hasPairedDevices: Bool
    let hasTailscaleState: Bool
    let agyBinaryFound: Bool?

    enum CodingKeys: String, CodingKey {
        case restoredFiles = "restored_files"
        case restoredBytes = "restored_bytes"
        case backupPath = "backup_path"
        case modelProvider = "model_provider"
        case dayStartHour = "day_start_hour"
        case hasPairedDevices = "has_paired_devices"
        case hasTailscaleState = "has_tailscale_state"
        case agyBinaryFound = "agy_binary_found"
    }
}

struct DesktopMigrationImportOutcome: Sendable, Equatable {
    let result: DesktopMigrationImportResult
    let startupWarning: String?
}

final class DesktopMigrationProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func attach(_ proc: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { return false }
        process = proc
        return true
    }

    func clear() {
        lock.lock()
        process = nil
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let running = process
        lock.unlock()
        guard let running, running.isRunning else { return }
        running.terminate()
    }
}

private enum DesktopMigrationFormatting {
    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, value), countStyle: .file)
    }

    static func timestamp(_ iso: String) -> String {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime]
        guard let date = parser.date(from: iso) else { return iso }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    static func modelLabel(provider: String, modelName: String) -> String {
        let p = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        let m = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let providerLabel = p.isEmpty ? "" : DesktopModelProvider(configProvider: p).name
        if !providerLabel.isEmpty && !m.isEmpty { return "\(providerLabel) · \(m)" }
        if !providerLabel.isEmpty { return providerLabel }
        if !m.isEmpty { return m }
        return String(localized: "未配置")
    }

    static var backupContentType: UTType {
        UTType("com.momoagent.migration-backup") ?? UTType(filenameExtension: "momobackup") ?? .data
    }

    static func defaultExportFilename() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return "MoMoAgent-\(formatter.string(from: Date())).momobackup"
    }
}

extension DesktopModel {
    private func migrationPythonExecutable() throws -> URL {
        let fm = FileManager.default
        if fm.isExecutableFile(atPath: runtimePython.path) {
            return runtimePython
        }
        for fallback in ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"] {
            if fm.isExecutableFile(atPath: fallback) {
                return URL(fileURLWithPath: fallback)
            }
        }
        throw DesktopError.message(String(localized: "未找到可用的 Python 运行环境，无法执行迁移。"))
    }

    var hasExistingDataForMigration: Bool {
        FileManager.default.fileExists(atPath: dataDirectory.appendingPathComponent("connection.json").path)
    }

    private var canPresentMigrationSheet: Bool {
        !isLivePreviewClient && !isMigrating && busy == nil && mainMigrationSheet == nil && settingsMigrationSheet == nil
    }

    func presentExportMigrationSheet() {
        guard canPresentMigrationSheet else { return }
        settingsMigrationSheet = .export
    }

    func presentImportMigrationPicker(fromMainWindow: Bool) {
        guard canPresentMigrationSheet else { return }
        let panel = NSOpenPanel()
        panel.title = String(localized: "选择 MoMo 迁移包")
        panel.prompt = String(localized: "选择")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [DesktopMigrationFormatting.backupContentType]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if fromMainWindow {
            mainMigrationSheet = .importArchive(url)
        } else {
            settingsMigrationSheet = .importArchive(url)
        }
    }

    func pickExportDestination() -> URL? {
        let panel = NSSavePanel()
        panel.title = String(localized: "导出 MoMo 迁移包")
        panel.prompt = String(localized: "导出")
        panel.nameFieldStringValue = DesktopMigrationFormatting.defaultExportFilename()
        panel.allowedContentTypes = [DesktopMigrationFormatting.backupContentType]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    func cancelActiveMigration() {
        activeMigrationProcessBox?.cancel()
    }

    func estimateMigrationExport() async throws -> DesktopMigrationEstimate {
        let data = try await runMigrationSubprocess(
            arguments: ["estimate-export", "--data-dir", dataDirectory.path],
            processBox: DesktopMigrationProcessBox(),
            onProgress: nil
        )
        return try JSONDecoder().decode(DesktopMigrationEstimate.self, from: data)
    }

    func inspectMigrationArchive(at url: URL) async throws -> DesktopMigrationManifest {
        let data = try await runMigrationSubprocess(
            arguments: ["inspect", "--input", url.path],
            processBox: DesktopMigrationProcessBox(),
            onProgress: nil
        )
        return try JSONDecoder().decode(DesktopMigrationManifest.self, from: data)
    }

    func exportMigration(
        to destination: URL,
        includeAudio: Bool,
        includeModels: Bool,
        stopLocalAfterExport: Bool,
        onProgress: @escaping @MainActor @Sendable (DesktopMigrationProgress) -> Void
    ) async throws -> DesktopMigrationExportResult {
        guard !isLivePreviewClient else {
            throw DesktopError.message(String(localized: "预览模式不支持导出迁移包。"))
        }
        guard !isMigrating else {
            throw DesktopError.message(String(localized: "已有迁移任务正在进行中。"))
        }
        let processBox = DesktopMigrationProcessBox()
        isMigrating = true
        activeMigrationProcessBox = processBox
        defer {
            activeMigrationProcessBox = nil
            isMigrating = false
        }

        var args = [
            "export",
            "--data-dir", dataDirectory.path,
            "--output", destination.path,
            "--day-start-hour", String(dayStartHour),
            "--progress",
        ]
        if !includeAudio { args.append("--exclude-audio") }
        if !includeModels { args.append("--exclude-models") }

        let data = try await runMigrationSubprocess(arguments: args, processBox: processBox, onProgress: onProgress)
        let result = try JSONDecoder().decode(DesktopMigrationExportResult.self, from: data)
        if stopLocalAfterExport {
            pausedForMigration = true
            await stopServicesForMigration(clearResume: true, clearLoadedState: false)
        }
        return result
    }

    func importMigration(
        from archiveURL: URL,
        onProgress: @escaping @MainActor @Sendable (DesktopMigrationProgress) -> Void
    ) async throws -> DesktopMigrationImportOutcome {
        guard !isLivePreviewClient else {
            throw DesktopError.message(String(localized: "预览模式不支持导入迁移包。"))
        }
        guard !isMigrating else {
            throw DesktopError.message(String(localized: "已有迁移任务正在进行中。"))
        }
        let processBox = DesktopMigrationProcessBox()
        isMigrating = true
        activeMigrationProcessBox = processBox
        let wasRunningBeforeImport = status?.agentOnline == true || UserDefaults.standard.bool(forKey: resumeKey)
        let wasPausedBeforeImport = pausedForMigration
        await stopServicesForMigration(clearResume: false, clearLoadedState: true)

        do {
            let data = try await runMigrationSubprocess(
                arguments: ["import", "--data-dir", dataDirectory.path, "--input", archiveURL.path, "--progress"],
                processBox: processBox,
                onProgress: onProgress
            )
            let result = try JSONDecoder().decode(DesktopMigrationImportResult.self, from: data)
            activeMigrationProcessBox = nil
            isMigrating = false
            let startupWarning = await reloadAfterMigration(startAgent: true, dayStartHour: result.dayStartHour)
            return DesktopMigrationImportOutcome(result: result, startupWarning: startupWarning)
        } catch {
            activeMigrationProcessBox = nil
            isMigrating = false
            if hasExistingDataForMigration && !wasPausedBeforeImport {
                await reloadAfterMigration(startAgent: wasRunningBeforeImport, dayStartHour: nil)
            } else {
                pausedForMigration = wasPausedBeforeImport
                startRefreshLoop()
            }
            throw error
        }
    }

    private func runMigrationSubprocess(
        arguments: [String],
        processBox: DesktopMigrationProcessBox,
        onProgress: (@MainActor @Sendable (DesktopMigrationProgress) -> Void)?
    ) async throws -> Data {
        let python = try migrationPythonExecutable()
        let script = repository.appendingPathComponent("Apps/MacApp/Runtime/momo_agent.py").path
        let useIsolation = hasBundledRuntime && python == runtimePython
        let repo = repository
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        var env = ProcessInfo.processInfo.environment.filter {
            ["PATH", "HOME", "USER", "LANG", "LC_ALL", "TMPDIR", "SHELL"].contains($0.key)
        }
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        if !appVersion.isEmpty { env["MOMO_APP_VERSION"] = appVersion }
        env["PATH"] = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path
            + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let capturedEnv = env

        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                let proc = Process()
                proc.executableURL = python
                proc.arguments = (useIsolation ? ["-I", "-B"] : ["-B"]) + [script] + arguments
                proc.environment = capturedEnv
                proc.currentDirectoryURL = repo
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                proc.standardOutput = stdoutPipe
                proc.standardError = stderrPipe
                proc.standardInput = FileHandle.nullDevice

                guard processBox.attach(proc) else { throw CancellationError() }
                defer { processBox.clear() }
                try proc.run()

                // Drain stdout concurrently on a separate detached task to prevent pipe buffer deadlocks.
                let stdoutHandle = stdoutPipe.fileHandleForReading
                let stdoutTask = Task.detached(priority: .userInitiated) { () -> Data in
                    let data = stdoutHandle.readDataToEndOfFile()
                    try? stdoutHandle.close()
                    return data
                }

                let stderrHandle = stderrPipe.fileHandleForReading
                var pendingBuffer = Data()
                var errorLines: [String] = []
                let prefix = "MOMO_MIGRATION "
                let decoder = JSONDecoder()

                while true {
                    let chunk = stderrHandle.availableData
                    if chunk.isEmpty { break }
                    pendingBuffer.append(chunk)
                    while let newlineIndex = pendingBuffer.firstIndex(of: 0x0A) {
                        let lineData = pendingBuffer.prefix(upTo: newlineIndex)
                        pendingBuffer.removeSubrange(...newlineIndex)
                        guard let line = String(data: lineData, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines),
                              !line.isEmpty else { continue }
                        if line.hasPrefix(prefix), let onProgress {
                            let jsonPart = Data(line.dropFirst(prefix.count).utf8)
                            if let event = try? decoder.decode(DesktopMigrationProgress.self, from: jsonPart) {
                                await onProgress(event)
                            }
                        } else if !line.hasPrefix(prefix) {
                            errorLines.append(line)
                        }
                    }
                }
                if !pendingBuffer.isEmpty,
                   let tail = String(data: pendingBuffer, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !tail.isEmpty, !tail.hasPrefix(prefix) {
                    errorLines.append(tail)
                }
                try? stderrHandle.close()

                proc.waitUntilExit()
                let stdoutData = await stdoutTask.value

                // Check exit status before cancellation so a late cancel after atomic commit never lies.
                if proc.terminationStatus == 0 {
                    return stdoutData
                }
                if processBox.isCancelled || Task.isCancelled {
                    throw CancellationError()
                }
                let rawError = errorLines.last ?? ""
                let cleaned = rawError.hasPrefix("MoMo runtime: ")
                    ? String(rawError.dropFirst("MoMo runtime: ".count))
                    : rawError
                if !cleaned.isEmpty {
                    throw DesktopError.message(cleaned)
                }
                throw DesktopError.message(String(localized: "迁移操作未能完成，请重试。"))
            }.value
        } onCancel: {
            processBox.cancel()
        }
    }
}

struct DesktopMigrationSheetView: View {
    @Bindable var model: DesktopModel
    let sheet: DesktopMigrationSheet
    let dismiss: () -> Void
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        switch sheet {
        case .export:
            DesktopExportMigrationSheet(model: model, dismiss: dismiss)
        case .importArchive(let url):
            DesktopImportMigrationSheet(
                model: model,
                archiveURL: url,
                dismiss: dismiss,
                openModelSettings: {
                    model.managingModel = true
                    openWindow(id: MoMoAgentMacApp.settingsID)
                },
                openDevicePermissions: {
                    model.managingConnection = true
                    openWindow(id: MoMoAgentMacApp.settingsID)
                }
            )
        }
    }
}

private struct DesktopMigrationProgressBody: View {
    let progress: DesktopMigrationProgress?
    let fallbackPhase: String
    let cancelTitle: LocalizedStringKey
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(progress?.localizedPhase ?? fallbackPhase)
                .font(.system(size: 13, weight: .medium))

            if let fraction = progress?.fraction {
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
            }

            if let progress {
                HStack {
                    Text("\(DesktopMigrationFormatting.bytes(progress.completedBytes)) / \(DesktopMigrationFormatting.bytes(progress.totalBytes))")
                    Spacer()
                    Text("\(progress.completedFiles) / \(progress.totalFiles)")
                }
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button(cancelTitle, action: onCancel)
            }
        }
    }
}

private struct DesktopExportMigrationSheet: View {
    @Bindable var model: DesktopModel
    let dismiss: () -> Void

    @State private var includeAudio = true
    @State private var includeModels = true
    @State private var stopLocalAfterExport = true
    @State private var estimate: DesktopMigrationEstimate?
    @State private var estimateError: String?
    @State private var loadingEstimate = true
    @State private var running = false
    @State private var progress: DesktopMigrationProgress?
    @State private var exportResult: DesktopMigrationExportResult?
    @State private var failure: String?

    private var estimatedSelectionBytes: Int64? {
        guard let estimate else { return nil }
        return estimate.coreBytes
            + (includeAudio ? estimate.audioBytes : 0)
            + (includeModels ? estimate.modelsBytes : 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Image(systemName: exportResult == nil ? "square.and.arrow.up" : "checkmark.circle.fill")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(exportResult == nil ? MoMoPalette.ink : .green)
                Text(exportResult == nil ? String(localized: "导出迁移包") : String(localized: "迁移包已导出"))
                    .font(.system(size: 17, weight: .semibold))
                Spacer()
            }

            if let result = exportResult {
                completedBody(result)
            } else if running {
                DesktopMigrationProgressBody(
                    progress: progress,
                    fallbackPhase: String(localized: "正在准备导出…"),
                    cancelTitle: "取消导出",
                    onCancel: { model.cancelActiveMigration() }
                )
            } else {
                configureBody
            }
        }
        .padding(22)
        .frame(width: 480)
        .interactiveDismissDisabled(running)
        .task {
            await loadEstimate()
        }
    }

    private var configureBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("将聊天记录、长期记忆、生活插画、连接器、手机配对及嵌入式 Tailnet 身份打包为单个 .momobackup 文件，方便一键搬到另一台 Mac 或做本地备份。")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $includeAudio) {
                    HStack {
                        Text("包含历史录音原音").font(.system(size: 13))
                        Spacer()
                        if let estimate {
                            Text(DesktopMigrationFormatting.bytes(estimate.audioBytes))
                                .font(.system(size: 12).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Toggle(isOn: $includeModels) {
                    HStack {
                        Text("包含本地语音模型").font(.system(size: 13))
                        Spacer()
                        if let estimate {
                            Text(DesktopMigrationFormatting.bytes(estimate.modelsBytes))
                                .font(.system(size: 12).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Divider()
                Toggle(isOn: $stopLocalAfterExport) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("导出后停止这台 Mac 上的 MoMo").font(.system(size: 13))
                        Text("换机推荐开启，避免两台 Mac 同时上线导致手机连接冲突。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(12)
            .background(MoMoPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            HStack {
                if loadingEstimate {
                    ProgressView().controlSize(.small)
                    Text("正在统计本地数据大小…").font(.system(size: 12)).foregroundStyle(.secondary)
                } else if let total = estimatedSelectionBytes {
                    Text("预计导出体积").font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer()
                    Text(DesktopMigrationFormatting.bytes(total))
                        .font(.system(size: 13, weight: .medium).monospacedDigit())
                }
            }

            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.top, 1)
                Text("迁移包默认不加密，内含录音、记忆与连接凭证，请妥善保管并在迁移完成后删除中转副本。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let error = failure ?? estimateError {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(MoMoPalette.failure)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("选择保存位置并导出") { startExport() }
                    .buttonStyle(.borderedProminent)
                    .disabled(loadingEstimate || estimateError != nil)
                    .accessibilityIdentifier("migration.export.start")
            }
        }
    }

    private func completedBody(_ result: DesktopMigrationExportResult) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("文件大小").foregroundStyle(.secondary)
                    Spacer()
                    Text(DesktopMigrationFormatting.bytes(result.archiveBytes)).monospacedDigit()
                }
                HStack {
                    Text("包含文件").foregroundStyle(.secondary)
                    Spacer()
                    Text("\(result.fileCount)").monospacedDigit()
                }
                if stopLocalAfterExport {
                    Text("这台 Mac 上的 MoMo 已停止运行。现在可以把文件拷贝到新 Mac 进行导入。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                }
            }
            .font(.system(size: 13))
            .padding(12)
            .background(MoMoPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            HStack {
                Button("在访达中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: result.path)])
                }
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func loadEstimate() async {
        loadingEstimate = true
        estimateError = nil
        do {
            estimate = try await model.estimateMigrationExport()
        } catch is CancellationError {
            return
        } catch {
            estimateError = error.localizedDescription
        }
        loadingEstimate = false
    }

    private func startExport() {
        guard let destination = model.pickExportDestination() else { return }
        failure = nil
        running = true
        progress = nil
        Task {
            do {
                let result = try await model.exportMigration(
                    to: destination,
                    includeAudio: includeAudio,
                    includeModels: includeModels,
                    stopLocalAfterExport: stopLocalAfterExport,
                    onProgress: { next in progress = next }
                )
                exportResult = result
            } catch is CancellationError {
                failure = String(localized: "已取消导出。")
            } catch {
                failure = error.localizedDescription
            }
            running = false
        }
    }
}

private struct DesktopImportMigrationSheet: View {
    @Bindable var model: DesktopModel
    let archiveURL: URL
    let dismiss: () -> Void
    let openModelSettings: () -> Void
    let openDevicePermissions: () -> Void

    @State private var manifest: DesktopMigrationManifest?
    @State private var inspectError: String?
    @State private var loadingInspect = true
    @State private var running = false
    @State private var progress: DesktopMigrationProgress?
    @State private var importOutcome: DesktopMigrationImportOutcome?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Image(systemName: importOutcome == nil ? "square.and.arrow.down" : "checkmark.circle.fill")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(importOutcome == nil ? MoMoPalette.ink : .green)
                Text(importOutcome == nil ? String(localized: "导入迁移包") : String(localized: "数据迁移完成"))
                    .font(.system(size: 17, weight: .semibold))
                Spacer()
            }

            if let outcome = importOutcome {
                completedBody(outcome)
            } else if running {
                DesktopMigrationProgressBody(
                    progress: progress,
                    fallbackPhase: String(localized: "正在停止本地服务并校验迁移包…"),
                    cancelTitle: "取消导入",
                    onCancel: { model.cancelActiveMigration() }
                )
            } else {
                previewBody
            }
        }
        .padding(22)
        .frame(width: 480)
        .interactiveDismissDisabled(running)
        .task {
            await loadManifest()
        }
    }

    private var previewBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            if loadingInspect {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在读取迁移包信息…").font(.system(size: 13)).foregroundStyle(.secondary)
                }
            } else if let manifest {
                VStack(alignment: .leading, spacing: 8) {
                    summaryRow("文件名称", value: archiveURL.lastPathComponent)
                    summaryRow("导出时间", value: DesktopMigrationFormatting.timestamp(manifest.exportedAt))
                    summaryRow("迁移包大小", value: DesktopMigrationFormatting.bytes(manifest.archiveBytes))
                    summaryRow("包含文件", value: "\(manifest.estimatedFiles)")
                    summaryRow("模型配置", value: DesktopMigrationFormatting.modelLabel(provider: manifest.modelProvider, modelName: manifest.modelName))
                    summaryRow("历史录音原音", value: manifest.includeAudio ? String(localized: "已包含") : String(localized: "未包含"))
                    summaryRow("本地语音模型", value: manifest.includeModels ? String(localized: "已包含") : String(localized: "未包含"))
                }
                .padding(12)
                .background(MoMoPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                if model.hasExistingDataForMigration {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(.top, 1)
                        Text("当前 Mac 上已有 MoMo 数据。导入前会自动把现有数据备份到同级目录后再替换，校验失败不会改动现有数据。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if let error = failure ?? inspectError {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(MoMoPalette.failure)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("开始导入") { startImport() }
                    .buttonStyle(.borderedProminent)
                    .disabled(loadingInspect || manifest == nil)
                    .accessibilityIdentifier("migration.import.start")
            }
        }
    }

    private func completedBody(_ outcome: DesktopMigrationImportOutcome) -> some View {
        let result = outcome.result
        let needsAgy = result.modelProvider == "agy" || result.modelProvider == "antigravity"
        let needsClaude = result.modelProvider == "anthropic" || result.modelProvider == "claude"
        return VStack(alignment: .leading, spacing: 14) {
            if let startupWarning = outcome.startupWarning {
                Text("已恢复 \(result.restoredFiles) 个文件（\(DesktopMigrationFormatting.bytes(result.restoredBytes))），但服务自动启动未完成：\(startupWarning)")
                    .font(.system(size: 13))
                    .foregroundStyle(MoMoPalette.failure)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("已恢复 \(result.restoredFiles) 个文件（\(DesktopMigrationFormatting.bytes(result.restoredBytes))），MoMo 服务已自动重新启动。")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("换机后还需确认").font(.system(size: 13, weight: .semibold))
                if needsAgy {
                    checklistRow(
                        icon: result.agyBinaryFound == true ? "person.crop.circle.badge.checkmark" : "exclamationmark.triangle",
                        text: result.agyBinaryFound == true
                            ? String(localized: "模型后端为 Antigravity（agy），请确认本机已完成 agy Google 账号登录。")
                            : String(localized: "模型后端为 Antigravity（agy），当前 Mac 未检测到 agy CLI，请先安装并登录 Google 账号。")
                    )
                } else if needsClaude {
                    checklistRow(
                        icon: "person.crop.circle",
                        text: String(localized: "模型后端为 Claude 订阅，请在这台 Mac 重新完成 Claude 登录授权。")
                    )
                }
                checklistRow(
                    icon: "lock.shield",
                    text: String(localized: "macOS 系统权限不会随文件迁移，请按需重新授予麦克风、辅助功能和屏幕录制权限。")
                )
                if result.hasPairedDevices || result.hasTailscaleState {
                    checklistRow(
                        icon: "iphone.and.arrow.forward",
                        text: String(localized: "请保持旧 Mac 上的 MoMo 处于停止状态，避免与这台 Mac 抢占手机连接。")
                    )
                }
                if let backupPath = result.backupPath {
                    HStack(spacing: 8) {
                        Image(systemName: "archivebox")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(width: 16)
                        Text("旧数据已备份在同级目录，确认无误后可手动清理。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Button("在访达中显示") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: backupPath)])
                        }
                        .font(.system(size: 12))
                        .buttonStyle(.link)
                    }
                }
            }
            .padding(12)
            .background(MoMoPalette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            HStack(spacing: 8) {
                if needsAgy || needsClaude {
                    Button("前往模型设置") {
                        dismiss()
                        openModelSettings()
                    }
                }
                Button("检查电脑权限") {
                    dismiss()
                    openDevicePermissions()
                }
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func summaryRow(_ title: LocalizedStringKey, value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 16)
            Text(value).lineLimit(1).truncationMode(.middle)
        }
        .font(.system(size: 13))
    }

    private func checklistRow(icon: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 16)
                .padding(.top, 2)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func loadManifest() async {
        loadingInspect = true
        inspectError = nil
        do {
            manifest = try await model.inspectMigrationArchive(at: archiveURL)
        } catch is CancellationError {
            return
        } catch {
            inspectError = error.localizedDescription
        }
        loadingInspect = false
    }

    private func startImport() {
        failure = nil
        running = true
        progress = nil
        Task {
            do {
                importOutcome = try await model.importMigration(
                    from: archiveURL,
                    onProgress: { next in progress = next }
                )
            } catch is CancellationError {
                failure = String(localized: "已取消导入，原有数据未改动。")
            } catch {
                failure = error.localizedDescription
            }
            running = false
        }
    }
}

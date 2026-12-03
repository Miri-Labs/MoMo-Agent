import SwiftUI
import AppKit

@main
struct MoMoAgentMacApp: App {
    static let settingsID = "momo.settings"
    @Environment(\.openWindow) private var openWindow
    @State private var launchSettings = ProcessInfo.processInfo.arguments.contains("--open-settings")
    @State private var model = DesktopModel()
    @State private var companion = DesktopCompanionController()
    var body: some Scene {
        WindowGroup("MoMo Agent", id: "main") {
            Group {
                if model.setupStep == .completed { DesktopRoot(model: model) }
                else { DesktopOnboarding(model: model) }
            }.tint(MoMoPalette.ink).foregroundStyle(MoMoPalette.ink).background(MoMoPalette.sidebar)
                .frame(minWidth: 820, minHeight: 620)
                .background(DesktopCompanionAttachment(model: model, companion: companion))
                .task {
                    await model.load()
                    if launchSettings {
                        launchSettings = false
                        openWindow(id: Self.settingsID)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in companion.remove(); model.shutdown() }
        }
        .defaultSize(width: 980, height: 740)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .appTermination) {
                if model.status?.agentOnline == true && !model.isLivePreviewClient {
                    Button("关闭桌面界面，保持 Mac 在线") { NSApp.hide(nil) }
                        .keyboardShortcut("q", modifiers: .command)
                    Button("停止 Mac 服务并退出") { NSApp.terminate(nil) }
                } else {
                    Button("退出 MoMo Agent") { NSApp.terminate(nil) }
                        .keyboardShortcut("q", modifiers: .command)
                }
            }
            CommandGroup(replacing: .appSettings) {
                Button("设置…") { openWindow(id: Self.settingsID) }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .sidebar) {
                Button("聊天") { model.selection = "chat" }
                    .keyboardShortcut("1", modifiers: .command)
                    .disabled(model.setupStep != .completed)
                Button("今日") { model.selection = "today" }
                    .keyboardShortcut("2", modifiers: .command)
                    .disabled(model.setupStep != .completed)
                Button("转录") { model.selection = "sources" }
                    .keyboardShortcut("3", modifiers: .command)
                    .disabled(model.setupStep != .completed)
                Button("记忆") { model.selection = "memory" }
                    .keyboardShortcut("4", modifiers: .command)
                    .disabled(model.setupStep != .completed)
            }
            CommandGroup(after: .windowArrangement) {
                Button("显示 MoMo") { companion.show() }.keyboardShortcut("m", modifiers: [.command, .shift])
            }
        }
        Window("设置", id: Self.settingsID) { DesktopSettings(model: model) }
            .defaultSize(width: 820, height: 560)
            .windowResizability(.contentMinSize)
            .windowToolbarStyle(.unified)
    }
}

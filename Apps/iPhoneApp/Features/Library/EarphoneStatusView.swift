import SwiftUI

struct EarphoneStatusPresentation {
    let device: CaptureDevice
    let title: String
    let subtitle: String
    let footerNote: String
    let indicator: WatchStatusPresentation.Indicator
    let isRunning: Bool

    var indicatorColor: Color {
        switch indicator {
        case .green: .green
        case .yellow: .yellow
        case .red: .red
        }
    }

    @MainActor init(_ runtime: EarphoneCaptureRuntime) {
        let currentDevice = runtime.settings.device
        device = currentDevice
        isRunning = runtime.isActive
        let isPhone = currentDevice == .phone
        let inputLabel = runtime.activeInputDisplayName
        let headsetLabel = runtime.headsetName ?? String(localized: "蓝牙耳机")
        if isPhone {
            footerNote = runtime.settings.preferBluetoothHighQualityRecording && EarphoneAudioRoute.supportsBluetoothHighQualityAPI
                ? String(localized: "已开启 AirPods 高音质优先；不支持时自动使用 iPhone 麦克风，听歌保持高音质。")
                : String(localized: "使用 iPhone 麦克风持续录音；听歌或看视频时蓝牙耳机保持高音质。")
            switch runtime.status {
            case .off:
                title = String(localized: "iPhone 录音已停止"); indicator = .yellow
                subtitle = String(localized: "点按开始录音")
            case .starting:
                title = String(localized: "正在开始 iPhone 录音"); indicator = .yellow
                subtitle = inputLabel
            case .recording:
                title = String(localized: "iPhone 正在录音"); indicator = .green
                subtitle = String(localized: "\(inputLabel) · 已录 \(Self.duration(runtime.savedSeconds))")
            case .otherAudioPlaying:
                title = String(localized: "iPhone 录音已暂停"); indicator = .yellow
                subtitle = String(localized: "稍后自动继续录音")
            case .headsetUnavailable:
                title = String(localized: "iPhone 麦克风暂不可用"); indicator = .yellow
                subtitle = String(localized: "请稍后重试")
            case .interrupted:
                title = String(localized: "iPhone 录音已中断"); indicator = .red
                subtitle = String(localized: "通话等占用麦克风，结束后自动恢复")
            case .failed(let message):
                title = String(localized: "iPhone 录音出错"); indicator = .red
                subtitle = message
            }
        } else {
            footerNote = runtime.settings.preferBluetoothHighQualityRecording && EarphoneAudioRoute.supportsBluetoothHighQualityAPI
                ? String(localized: "已开启 AirPods 高音质优先；不支持时自动回退标准蓝牙麦，其他 App 播放时暂停保存。")
                : String(localized: "只保存耳机麦克风的声音；其他 App 播放声音时暂停保存。")
            switch runtime.status {
            case .off:
                title = String(localized: "耳机录音已停止"); indicator = .yellow
                subtitle = String(localized: "点按开始录音")
            case .starting:
                title = String(localized: "正在开始耳机录音"); indicator = .yellow
                subtitle = headsetLabel
            case .recording:
                title = String(localized: "耳机正在录音"); indicator = .green
                subtitle = String(localized: "\(inputLabel) · 已录 \(Self.duration(runtime.savedSeconds))")
            case .otherAudioPlaying:
                title = String(localized: "正在播放，暂停录音"); indicator = .yellow
                subtitle = String(localized: "声音停止后自动继续录音")
            case .headsetUnavailable:
                title = String(localized: "耳机未连接"); indicator = .yellow
                subtitle = String(localized: "在系统设置的蓝牙中连接耳机后自动开始")
            case .interrupted:
                title = String(localized: "耳机录音已中断"); indicator = .red
                subtitle = String(localized: "通话等占用麦克风，结束后自动恢复")
            case .failed(let message):
                title = String(localized: "耳机录音出错"); indicator = .red
                subtitle = message
            }
        }
    }

    static func duration(_ seconds: TimeInterval) -> String {
        Duration.seconds(max(0, seconds)).formatted(.time(pattern: .hourMinuteSecond))
    }
}

struct EarphoneStatusPopover: View {
    let runtime: EarphoneCaptureRuntime
    var accessibilityPrefix = "assistant"
    var openLibrary: (() -> Void)? = nil
    @State private var working = false

    var body: some View {
        let status = EarphoneStatusPresentation(runtime)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: status.device.symbol).font(.system(size: 20))
                Text(status.title).phoneText(.section)
                    .accessibilityIdentifier("\(accessibilityPrefix).earphoneStatus.title")
                Spacer(minLength: 0)
                Circle().fill(status.indicatorColor).frame(width: 8, height: 8)
                    .accessibilityLabel(status.indicator.title)
            }
            Text(status.subtitle).phoneText(.metadata).foregroundStyle(MoMoPalette.muted)
                .fixedSize(horizontal: false, vertical: true)
            Text(status.footerNote)
                .phoneText(.metadata).foregroundStyle(MoMoPalette.muted)
                .fixedSize(horizontal: false, vertical: true)
            if let warning = runtime.watchActiveWarning {
                Text(warning).phoneText(.metadata).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let failure = runtime.deliveryFailure {
                Text(failure).phoneText(.metadata).foregroundStyle(MoMoPalette.failure)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Button {
                working = true
                Task {
                    if status.isRunning { await runtime.stop() } else { await runtime.start() }
                    working = false
                }
            } label: {
                Text(status.isRunning ? "停止录音" : "开始录音")
            }
            .buttonStyle(PhoneActionButtonStyle())
            .disabled(working)
            .accessibilityIdentifier("\(accessibilityPrefix).earphoneStatus.toggle")
            if let openLibrary {
                Button(action: openLibrary) {
                    HStack {
                        Text("查看录音")
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                    }.phoneText(.metadata).frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("\(accessibilityPrefix).earphoneStatus.openLibrary")
            }
        }
        .padding(20).frame(width: 292, alignment: .leading)
        .foregroundStyle(MoMoPalette.ink)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("\(accessibilityPrefix).earphoneStatus.popover")
        .presentationBackground(MoMoPalette.paper)
    }
}

struct CaptureSwitchNoticeView: View {
    enum Style { case card, bar }
    let notice: CaptureDeviceSwitchNotice
    let style: Style
    let identifier: String
    var dismissIdentifier: String? = nil
    let onDismiss: () -> Void

    var body: some View {
        let isCard = style == .card
        let isWarning = notice.tone == .warning
        let borderColor = isWarning ? Color.orange.opacity(0.35) : MoMoPalette.line
        HStack(alignment: isCard ? .top : .center, spacing: 10) {
            Image(systemName: notice.symbol)
                .font(.system(size: isCard ? 16 : 15, weight: .semibold))
                .foregroundStyle(isWarning ? Color.orange : MoMoPalette.ink)
                .frame(width: 22, height: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: isCard ? 3 : 2) {
                Text(notice.title)
                    .font(isCard ? .body : .footnote.weight(.semibold))
                    .foregroundStyle(MoMoPalette.ink)
                if let detail = notice.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(MoMoPalette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: isCard ? 12 : 11, weight: .semibold))
                    .foregroundStyle(MoMoPalette.muted)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
            .accessibilityIdentifier(dismissIdentifier ?? "\(identifier).dismiss")
        }
        .padding(.horizontal, isCard ? 16 : 14)
        .padding(.vertical, isCard ? 12 : 10)
        .background {
            if isCard {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(isWarning ? Color.orange.opacity(0.12) : MoMoPalette.surface)
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(borderColor, lineWidth: 0.75)
                    }
            } else {
                Rectangle().fill(.regularMaterial)
                    .overlay(alignment: .bottom) { Rectangle().fill(borderColor).frame(height: 0.5) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }
}

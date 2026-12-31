import SwiftUI
import UIKit

struct CaptureDeviceSettingsView: View {
    let runtime: EarphoneCaptureRuntime
    @State private var switching = false

    var body: some View {
        List {
            if let notice = runtime.switchNotice {
                Section {
                    CaptureSwitchNoticeView(
                        notice: notice,
                        style: .card,
                        identifier: "settings.captureDevice.switchNotice",
                        onDismiss: { runtime.dismissSwitchNotice() }
                    )
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            }
            Section {
                ForEach(CaptureDevice.allCases) { device in
                    Button {
                        guard !switching, runtime.settings.device != device else { return }
                        switching = true
                        Task {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            await runtime.select(device)
                            switching = false
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Label {
                                Text(device.title)
                                    .foregroundStyle(.primary)
                            } icon: {
                                Image(systemName: device.symbol)
                                    .symbolVariant(.none)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 12)
                            if runtime.settings.device == device {
                                Image(systemName: "checkmark")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(MoMoPalette.ink)
                                    .accessibilityHidden(true)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(switching)
                    .accessibilityAddTraits(runtime.settings.device == device ? .isSelected : [])
                    .accessibilityIdentifier("settings.captureDevice.\(device.rawValue)")
                }
            } footer: {
                switch runtime.settings.device {
                case .phone:
                    Text("同一时间只用一个设备录音。切换时会自动停止旧设备。")
                case .watch:
                    Text("使用 Apple Watch 独立录音并自动同步至 iPhone 与 Mac。切换回手表时会自动停止 iPhone 录音。")
                }
            }
            if let warning = runtime.watchActiveWarning,
               runtime.settings.device.capturesOnPhone,
               runtime.switchNotice?.tone != .warning {
                Section {
                    CaptureSwitchNoticeView(
                        notice: CaptureDeviceSwitchNotice(
                            symbol: "applewatch.radiowaves.left.and.right",
                            title: warning,
                            tone: .warning
                        ),
                        style: .card,
                        identifier: "settings.captureDevice.watchWarning",
                        onDismiss: nil
                    )
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            }
            if runtime.settings.device == .phone {
                Section {
                    LabeledContent("当前输入", value: runtime.activeInputDisplayName)
                    LabeledContent("状态", value: EarphoneStatusPresentation(runtime).title)
                    if runtime.savedSeconds > 0 {
                        LabeledContent("本次已录") {
                            Text(EarphoneStatusPresentation.duration(runtime.savedSeconds))
                                .monospacedDigit()
                        }
                    }
                } footer: {
                    Text("使用 iPhone 麦克风持续录音并自动同步至 Mac 转录。听歌、刷视频或导航时蓝牙耳机保持高音质不中断；通话或微信语音期间自动暂停并在结束后尝试恢复。")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("录音设备")
        .navigationBarTitleDisplayMode(.inline)
    }
}

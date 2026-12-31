import SwiftUI
import UIKit

struct CaptureDeviceSettingsView: View {
    let runtime: EarphoneCaptureRuntime
    @State private var switching = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("同一时间只用一个设备录音。切换时会自动停止旧设备。")
                    .phoneText(.metadata).foregroundStyle(MoMoPalette.muted)
                if let notice = runtime.switchNotice {
                    CaptureSwitchNoticeView(
                        notice: notice,
                        style: .card,
                        identifier: "settings.captureDevice.switchNotice",
                        onDismiss: { runtime.dismissSwitchNotice() }
                    )
                }
                VStack(spacing: 0) {
                    ForEach(CaptureDevice.allCases) { device in
                        if device != CaptureDevice.allCases.first { Divider().padding(.leading, 18) }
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
                                Image(systemName: device.symbol).frame(width: 22).accessibilityHidden(true)
                                Text(device.title).phoneText(.body)
                                Spacer(minLength: 12)
                                if runtime.settings.device == device {
                                    Image(systemName: "checkmark").accessibilityHidden(true)
                                }
                            }
                            .foregroundStyle(MoMoPalette.ink)
                            .padding(.horizontal, 18).frame(minHeight: 58)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(switching)
                        .accessibilityAddTraits(runtime.settings.device == device ? .isSelected : [])
                        .accessibilityIdentifier("settings.captureDevice.\(device.rawValue)")
                    }
                }
                .background(MoMoPalette.surface, in: RoundedRectangle(cornerRadius: 20))
                if let warning = runtime.watchActiveWarning, runtime.settings.device.capturesOnPhone {
                    warningBanner(warning)
                }
                switch runtime.settings.device {
                case .phone:
                    phoneDetails
                case .earphone:
                    earphoneDetails
                case .watch:
                    watchDetails
                }
            }
            .padding(24)
        }
        .phonePageSurface()
        .navigationTitle("录音设备")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func warningBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "applewatch.radiowaves.left.and.right")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(message)
                .phoneText(.metadata)
                .foregroundStyle(MoMoPalette.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 0.75)
        }
        .accessibilityIdentifier("settings.captureDevice.watchWarning")
    }

    @ViewBuilder private var phoneDetails: some View {
        PhoneSettingsSurface {
            PhoneSettingsValueRow(title: String(localized: "当前输入"),
                                  value: Text(runtime.activeInputDisplayName))
                .padding(.horizontal, 18)
            Divider().padding(.leading, 18)
            PhoneSettingsValueRow(title: String(localized: "状态"),
                                  value: Text(EarphoneStatusPresentation(runtime).title))
                .padding(.horizontal, 18)
            if runtime.savedSeconds > 0 {
                Divider().padding(.leading, 18)
                PhoneSettingsValueRow(title: String(localized: "本次已录"),
                                      value: Text(EarphoneStatusPresentation.duration(runtime.savedSeconds)).monospacedDigit())
                    .padding(.horizontal, 18)
            }
        }
        bluetoothHighQualityToggleSection
        Text("使用 iPhone 麦克风持续录音并自动同步至 Mac 转录。听歌、刷视频或导航时蓝牙耳机保持高音质不中断；通话或微信语音期间自动暂停并在结束后尝试恢复。")
            .phoneText(.metadata).foregroundStyle(MoMoPalette.muted)
    }

    @ViewBuilder private var earphoneDetails: some View {
        PhoneSettingsSurface {
            PhoneSettingsValueRow(title: String(localized: "当前耳机"),
                                  value: Text(runtime.headsetName ?? String(localized: "未连接")))
                .padding(.horizontal, 18)
            Divider().padding(.leading, 18)
            PhoneSettingsValueRow(title: String(localized: "状态"), value: Text(EarphoneStatusPresentation(runtime).title))
                .padding(.horizontal, 18)
        }
        bluetoothHighQualityToggleSection
        Text("MoMo Agent 不能自行连接耳机。请先在系统设置的蓝牙中连接；打开 App 时自动开始录音。")
            .phoneText(.metadata).foregroundStyle(MoMoPalette.muted)
        Text("只保存耳机麦克风的声音。其他 App 播放声音时，耳机保持高音质并暂停保存，声音停止 1 秒后自动继续录音；录音期间耳机按键无法恢复播放。")
            .phoneText(.metadata).foregroundStyle(MoMoPalette.muted)
    }

    @ViewBuilder private var watchDetails: some View {
        Text("使用 Apple Watch 独立录音并自动同步至 iPhone 与 Mac。切换回手表时会自动停止 iPhone 或蓝牙耳机录音。")
            .phoneText(.metadata).foregroundStyle(MoMoPalette.muted)
    }

    @ViewBuilder private var bluetoothHighQualityToggleSection: some View {
        if EarphoneAudioRoute.supportsBluetoothHighQualityAPI {
            PhoneSettingsSurface {
                Toggle(isOn: Binding(
                    get: { runtime.settings.preferBluetoothHighQualityRecording },
                    set: { runtime.setPreferBluetoothHighQualityRecording($0) }
                )) {
                    Text("优先使用 AirPods 高音质麦")
                        .phoneText(.body)
                }
                .tint(MoMoPalette.ink)
                .padding(.horizontal, 18)
                .frame(minHeight: 54)
                .accessibilityIdentifier("settings.captureDevice.bluetoothHighQuality")
            }
            Text("需要 iOS 26 及支持的 AirPods（如 AirPods Pro 2/3、AirPods 4），开启后收音与耳机立体声播放可同时保持高音质；其他耳机或旧机型将自动平滑回退，不会降质。")
                .phoneText(.metadata).foregroundStyle(MoMoPalette.muted)
        } else {
            Text("升级至 iOS 26 及以上系统后，可额外开启 AirPods 高音质麦克风录音；当前系统默认保持蓝牙高音质播放。")
                .phoneText(.metadata).foregroundStyle(MoMoPalette.muted)
        }
    }
}

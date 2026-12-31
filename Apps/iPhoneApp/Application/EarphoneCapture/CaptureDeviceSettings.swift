import Foundation
import Observation

enum CaptureDevice: String, CaseIterable, Identifiable, Sendable {
    case watch, phone, earphone
    var id: String { rawValue }
    var title: String {
        switch self {
        case .watch: String(localized: "Apple Watch")
        case .phone: String(localized: "iPhone")
        case .earphone: String(localized: "蓝牙耳机")
        }
    }
    var symbol: String {
        switch self {
        case .watch: "applewatch"
        case .phone: "iphone"
        case .earphone: "headphones"
        }
    }
    /// True for capture modes driven by the iPhone audio session (`iPhone` built-in mic or Bluetooth earphone).
    var capturesOnPhone: Bool { self == .phone || self == .earphone }
}

/// One recording device at a time. Apple Watch stays the default, so existing users see no change.
@MainActor @Observable
final class CaptureDeviceSettings {
    static let deviceKey = "capture.device"
    static let earphoneStoppedKey = "capture.earphoneStoppedByUser"
    static let preferBluetoothHighQualityKey = "capture.preferBluetoothHighQualityRecording"
    private(set) var device: CaptureDevice
    /// A manual stop is respected across launches until the user starts again.
    private(set) var earphoneStoppedByUser: Bool
    /// iOS 26+ opt-in for full-bandwidth Bluetooth microphone capture (H2 AirPods). Defaults off.
    private(set) var preferBluetoothHighQualityRecording: Bool
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        device = defaults.string(forKey: Self.deviceKey).flatMap(CaptureDevice.init(rawValue:)) ?? .watch
        earphoneStoppedByUser = defaults.bool(forKey: Self.earphoneStoppedKey)
        preferBluetoothHighQualityRecording = defaults.bool(forKey: Self.preferBluetoothHighQualityKey)
    }

    func select(_ device: CaptureDevice) {
        guard self.device != device else { return }
        self.device = device
        defaults.set(device.rawValue, forKey: Self.deviceKey)
        // Choosing a phone-hosted capture device is an explicit request to record with it.
        if device.capturesOnPhone { setEarphoneStoppedByUser(false) }
    }

    func setEarphoneStoppedByUser(_ stopped: Bool) {
        earphoneStoppedByUser = stopped
        defaults.set(stopped, forKey: Self.earphoneStoppedKey)
    }

    func setPreferBluetoothHighQualityRecording(_ enabled: Bool) {
        guard preferBluetoothHighQualityRecording != enabled else { return }
        preferBluetoothHighQualityRecording = enabled
        defaults.set(enabled, forKey: Self.preferBluetoothHighQualityKey)
    }
}

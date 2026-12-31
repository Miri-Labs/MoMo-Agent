import Foundation
import Observation
import MoMoContracts

enum CaptureDevice: String, CaseIterable, Identifiable, Sendable {
    case watch, phone
    var id: String { rawValue }
    var title: String { self == .watch ? String(localized: "Apple Watch") : String(localized: "iPhone") }
    var symbol: String { self == .watch ? "applewatch" : "iphone" }
    /// True for capture driven by the iPhone audio session (iPhone built-in mic or supported AirPods HQ mic).
    var capturesOnPhone: Bool { self == .phone }
}

/// One recording device at a time. Apple Watch stays the default, so existing users see no change.
@MainActor @Observable
final class CaptureDeviceSettings {
    static let deviceKey = "capture.device"
    static let earphoneStoppedKey = "capture.earphoneStoppedByUser"
    static let captureLeaseKey = "capture.lease"
    static let captureLeaseLibraryKey = "capture.leaseLibraryID"
    private static let legacyEarphoneRawValue = "earphone"

    private(set) var device: CaptureDevice
    /// A manual stop is respected across launches until the user starts again.
    private(set) var earphoneStoppedByUser: Bool
    /// Declarative LWW-Lamport capture lease persisted alongside device preference.
    private(set) var captureLease: CaptureLease
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard, libraryInstanceID: UUID? = nil) {
        self.defaults = defaults
        let storedRaw = defaults.string(forKey: Self.deviceKey)
        if storedRaw == Self.legacyEarphoneRawValue {
            device = .phone
            defaults.set(CaptureDevice.phone.rawValue, forKey: Self.deviceKey)
        } else {
            device = storedRaw.flatMap(CaptureDevice.init(rawValue:)) ?? .watch
        }
        earphoneStoppedByUser = defaults.bool(forKey: Self.earphoneStoppedKey)

        let storedLibrary = defaults.string(forKey: Self.captureLeaseLibraryKey).flatMap(UUID.init(uuidString:))
        if let libraryInstanceID, storedLibrary != libraryInstanceID {
            defaults.set(libraryInstanceID.uuidString, forKey: Self.captureLeaseLibraryKey)
            if storedLibrary != nil {
                defaults.removeObject(forKey: Self.captureLeaseKey)
                captureLease = .initial
                return
            }
        }
        captureLease = defaults.data(forKey: Self.captureLeaseKey)
            .flatMap { try? WireJSON.decode(CaptureLease.self, from: $0) } ?? .initial
    }

    func select(_ device: CaptureDevice) {
        guard self.device != device else { return }
        self.device = device
        defaults.set(device.rawValue, forKey: Self.deviceKey)
        if device.capturesOnPhone { setEarphoneStoppedByUser(false) }
    }

    func setEarphoneStoppedByUser(_ stopped: Bool) {
        earphoneStoppedByUser = stopped
        defaults.set(stopped, forKey: Self.earphoneStoppedKey)
    }

    @discardableResult
    func commitPhoneCaptureClaim() -> CaptureLease { commitLease(holder: .phone, device: .phone, stoppedByUser: false) }

    @discardableResult
    func commitReleaseToWatch() -> CaptureLease { commitLease(holder: nil, device: .watch) }

    @discardableResult
    func commitPhoneStopped() -> CaptureLease { commitLease(holder: nil, stoppedByUser: true) }

    /// Persists a CRDT-merged lease without incrementing `lamport`.
    func applyMergedLease(_ merged: CaptureLease, switchToWatch: Bool) {
        if captureLease != merged {
            captureLease = merged
            persistLease(merged)
        }
        if switchToWatch { select(.watch) }
    }

    private func commitLease(
        holder: DeviceRole?,
        device nextDevice: CaptureDevice? = nil,
        stoppedByUser: Bool? = nil
    ) -> CaptureLease {
        let next = captureLease.next(holder: holder, by: .phone)
        if let nextDevice { select(nextDevice) }
        if let stoppedByUser { setEarphoneStoppedByUser(stoppedByUser) }
        captureLease = next
        persistLease(next)
        return next
    }

    private func persistLease(_ lease: CaptureLease) {
        if let data = try? WireJSON.encode(lease) {
            defaults.set(data, forKey: Self.captureLeaseKey)
        }
    }
}

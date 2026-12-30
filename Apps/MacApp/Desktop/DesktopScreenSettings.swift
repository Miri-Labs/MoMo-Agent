import CoreGraphics
import Foundation

enum ScreenCaptureMode: String, CaseIterable, Codable, Identifiable, Equatable, Sendable {
    case off
    case metadataOnly = "metadata_only"
    case full
    var id: Self { self }
}

enum ScreenDefaultEgress: String, CaseIterable, Codable, Identifiable, Equatable, Sendable {
    case redactedCloudOK = "redacted_cloud_ok"
    case localOnly = "local_only"
    var id: Self { self }
}

/// Configuration shared between Swift `DesktopScreenObserver` and Python `/v1/streams/screen/config`.
struct DesktopScreenConfig: Codable, Equatable, Sendable {
    static let defaultLocalOnlyApps: [String] = ["com.tencent.xinWeChat"]
    static let `default` = DesktopScreenConfig()

    var enabled: Bool
    var mode: ScreenCaptureMode
    var keyframeRetentionHours: Int
    var keyframeMaxMB: Int
    var defaultEgressPolicy: ScreenDefaultEgress
    var excludedApps: [String]
    var localOnlyApps: [String]

    enum CodingKeys: String, CodingKey {
        case enabled, mode
        case keyframeRetentionHours = "keyframe_retention_hours"
        case keyframeMaxMB = "keyframe_max_mb"
        case defaultEgressPolicy = "default_egress_policy"
        case excludedApps = "excluded_apps"
        case localOnlyApps = "local_only_apps"
    }

    init(
        enabled: Bool = false,
        mode: ScreenCaptureMode = .full,
        keyframeRetentionHours: Int = 24,
        keyframeMaxMB: Int = 200,
        defaultEgressPolicy: ScreenDefaultEgress = .redactedCloudOK,
        excludedApps: [String] = [],
        localOnlyApps: [String] = DesktopScreenConfig.defaultLocalOnlyApps
    ) {
        self.enabled = enabled
        self.mode = mode
        self.keyframeRetentionHours = keyframeRetentionHours
        self.keyframeMaxMB = keyframeMaxMB
        self.defaultEgressPolicy = defaultEgressPolicy
        self.excludedApps = excludedApps
        self.localOnlyApps = localOnlyApps
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self = DesktopScreenConfig(
            enabled: try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false,
            mode: try c.decodeIfPresent(ScreenCaptureMode.self, forKey: .mode) ?? .full,
            keyframeRetentionHours: try c.decodeIfPresent(Int.self, forKey: .keyframeRetentionHours) ?? 24,
            keyframeMaxMB: try c.decodeIfPresent(Int.self, forKey: .keyframeMaxMB) ?? 200,
            defaultEgressPolicy: try c.decodeIfPresent(ScreenDefaultEgress.self, forKey: .defaultEgressPolicy) ?? .redactedCloudOK,
            excludedApps: try c.decodeIfPresent([String].self, forKey: .excludedApps) ?? [],
            localOnlyApps: try c.decodeIfPresent([String].self, forKey: .localOnlyApps) ?? Self.defaultLocalOnlyApps
        ).clamped()
    }

    var effectiveMode: ScreenCaptureMode { enabled ? mode : .off }

    func clamped() -> DesktopScreenConfig {
        let clean: ([String]) -> [String] = {
            Array(Set($0.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
        }
        return DesktopScreenConfig(
            enabled: enabled, mode: mode,
            keyframeRetentionHours: min(168, max(0, keyframeRetentionHours)),
            keyframeMaxMB: min(2048, max(0, keyframeMaxMB)),
            defaultEgressPolicy: defaultEgressPolicy,
            excludedApps: clean(excludedApps),
            localOnlyApps: clean(localOnlyApps)
        )
    }
}

/// Deterministic local privacy firewall evaluated BEFORE any screenshot capture or OCR.
enum ScreenPrivacyFirewall {
    static let builtinExcludedBundles: Set<String> = [
        "com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop",
        "com.apple.keychainaccess", "com.apple.passwords", "org.keepassxc.keepassxc",
        "com.apple.securityagent", "com.apple.localauthentication.uiagent",
    ]
    static let incognitoTitleMarkers = ["incognito", "private browsing", "inprivate", "无痕", "无痕式", "私密浏览"]

    enum Decision: Equatable, Sendable { case allow, block(reason: String) }

    static func evaluate(bundleID: String, windowTitle: String, secureInputActive: Bool, userExcludedBundles: [String]) -> Decision {
        if secureInputActive { return .block(reason: "secure_input") }
        let bundle = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !bundle.isEmpty {
            if builtinExcludedBundles.contains(bundle) { return .block(reason: "builtin_excluded_app") }
            if userExcludedBundles.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == bundle }) {
                return .block(reason: "user_excluded_app")
            }
        }
        let title = windowTitle.lowercased()
        if !title.isEmpty && incognitoTitleMarkers.contains(where: { title.contains($0) }) {
            return .block(reason: "incognito_window")
        }
        return .allow
    }
}

/// 64-bit horizontal difference hash (dHash) over a 9x8 grayscale sample for frame deduplication.
enum PerceptualDHash {
    static let width = 9
    static let height = 8

    static func hash(luma9x8: [UInt8]) -> UInt64 {
        guard luma9x8.count >= width * height else { return 0 }
        var bits: UInt64 = 0, shift: UInt64 = 0
        for row in 0..<height {
            let base = row * width
            for col in 0..<(width - 1) {
                if luma9x8[base + col] > luma9x8[base + col + 1] { bits |= (UInt64(1) << shift) }
                shift += 1
            }
        }
        return bits
    }

    static func hash(cgImage: CGImage) -> UInt64? {
        var buffer = [UInt8](repeating: 0, count: width * height)
        let ok: Bool = buffer.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress,
                  let ctx = CGContext(
                      data: ptr, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? hash(luma9x8: buffer) : nil
    }

    static func hammingDistance(_ lhs: UInt64, _ rhs: UInt64) -> Int { (lhs ^ rhs).nonzeroBitCount }
    static func isDuplicate(_ lhs: UInt64, _ rhs: UInt64, maxDistance: Int = 4) -> Bool { hammingDistance(lhs, rhs) <= maxDistance }
    static func hexString(_ value: UInt64) -> String { String(format: "%016llx", value) }
}

struct ScreenPowerSnapshot: Equatable, Sendable {
    let isOnACPower: Bool
    let isLowPowerMode: Bool
    let batteryPercent: Int?
    let hidIdleSeconds: Double
    let isScreenLocked: Bool
}

struct ScreenThrottleDecision: Equatable, Sendable {
    let shouldCapture: Bool
    let effectiveMode: ScreenCaptureMode
    let debounceSeconds: TimeInterval
    let heartbeatSeconds: TimeInterval
    let minCooldownSeconds: TimeInterval
    let skipReason: String?
}

/// Event-driven + battery-aware capture pacing policy.
enum ScreenThrottlePolicy {
    static let idleSkipSeconds: Double = 60.0
    static let acDebounceSeconds: TimeInterval = 2.5
    static let acHeartbeatSeconds: TimeInterval = 45.0
    static let acCooldownSeconds: TimeInterval = 5.0
    static let batteryDebounceSeconds: TimeInterval = 4.0
    static let batteryHeartbeatSeconds: TimeInterval = 90.0
    static let batteryCooldownSeconds: TimeInterval = 10.0

    private static func skip(_ reason: String) -> ScreenThrottleDecision {
        ScreenThrottleDecision(
            shouldCapture: false, effectiveMode: .off,
            debounceSeconds: acDebounceSeconds, heartbeatSeconds: acHeartbeatSeconds,
            minCooldownSeconds: acCooldownSeconds, skipReason: reason
        )
    }

    static func evaluate(config: DesktopScreenConfig, power: ScreenPowerSnapshot) -> ScreenThrottleDecision {
        let baseMode = config.effectiveMode
        if baseMode == .off { return skip("disabled") }
        if power.isScreenLocked { return skip("screen_locked") }
        if power.hidIdleSeconds >= idleSkipSeconds { return skip("hid_idle") }

        let lowBatteryOnDC = !power.isOnACPower && (power.batteryPercent ?? 100) < 20
        let mode: ScreenCaptureMode = (baseMode == .full && (power.isLowPowerMode || lowBatteryOnDC)) ? .metadataOnly : baseMode
        return ScreenThrottleDecision(
            shouldCapture: true,
            effectiveMode: mode,
            debounceSeconds: power.isOnACPower ? acDebounceSeconds : batteryDebounceSeconds,
            heartbeatSeconds: power.isOnACPower ? acHeartbeatSeconds : batteryHeartbeatSeconds,
            minCooldownSeconds: power.isOnACPower ? acCooldownSeconds : batteryCooldownSeconds,
            skipReason: nil
        )
    }
}

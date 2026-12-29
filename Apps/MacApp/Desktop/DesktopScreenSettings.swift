import CoreGraphics
import Foundation

/// Capture fidelity mode for the Mac screen activity stream.
enum ScreenCaptureMode: String, CaseIterable, Codable, Identifiable, Equatable, Sendable {
    case off
    case metadataOnly = "metadata_only"
    case full

    var id: Self { self }
}

/// Default egress policy for screen stream events written by the Mac observer.
enum ScreenDefaultEgress: String, CaseIterable, Codable, Identifiable, Equatable, Sendable {
    case redactedCloudOK = "redacted_cloud_ok"
    case localOnly = "local_only"

    var id: Self { self }
}

/// Configuration shared between Swift `DesktopScreenObserver` and Python `/v1/streams/screen/config`.
struct DesktopScreenConfig: Codable, Equatable, Sendable {
    static let defaultLocalOnlyApps: [String] = ["com.tencent.xinWeChat"]

    static let `default` = DesktopScreenConfig(
        enabled: false,
        mode: .full,
        keyframeRetentionHours: 24,
        keyframeMaxMB: 200,
        defaultEgressPolicy: .redactedCloudOK,
        excludedApps: [],
        localOnlyApps: defaultLocalOnlyApps
    )

    var enabled: Bool
    var mode: ScreenCaptureMode
    var keyframeRetentionHours: Int
    var keyframeMaxMB: Int
    var defaultEgressPolicy: ScreenDefaultEgress
    var excludedApps: [String]
    var localOnlyApps: [String]

    enum CodingKeys: String, CodingKey {
        case enabled
        case mode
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
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        let mode = try container.decodeIfPresent(ScreenCaptureMode.self, forKey: .mode) ?? .full
        let retention = try container.decodeIfPresent(Int.self, forKey: .keyframeRetentionHours) ?? 24
        let maxMB = try container.decodeIfPresent(Int.self, forKey: .keyframeMaxMB) ?? 200
        let egress = try container.decodeIfPresent(ScreenDefaultEgress.self, forKey: .defaultEgressPolicy) ?? .redactedCloudOK
        let excluded = try container.decodeIfPresent([String].self, forKey: .excludedApps) ?? []
        let localOnly = try container.decodeIfPresent([String].self, forKey: .localOnlyApps) ?? Self.defaultLocalOnlyApps
        self = DesktopScreenConfig(
            enabled: enabled,
            mode: mode,
            keyframeRetentionHours: retention,
            keyframeMaxMB: maxMB,
            defaultEgressPolicy: egress,
            excludedApps: excluded,
            localOnlyApps: localOnly
        ).clamped()
    }

    var effectiveMode: ScreenCaptureMode {
        enabled ? mode : .off
    }

    func clamped() -> DesktopScreenConfig {
        let cleanExcluded = Array(Set(excludedApps.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
        let cleanLocalOnly = Array(Set(localOnlyApps.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
        return DesktopScreenConfig(
            enabled: enabled,
            mode: mode,
            keyframeRetentionHours: min(168, max(0, keyframeRetentionHours)),
            keyframeMaxMB: min(2048, max(0, keyframeMaxMB)),
            defaultEgressPolicy: defaultEgressPolicy,
            excludedApps: cleanExcluded,
            localOnlyApps: cleanLocalOnly
        )
    }
}

/// Deterministic local privacy firewall evaluated BEFORE any screenshot capture or OCR.
enum ScreenPrivacyFirewall {
    /// Non-overridable password managers and macOS system authentication agents.
    static let builtinExcludedBundles: Set<String> = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "com.apple.keychainaccess",
        "com.apple.passwords",
        "org.keepassxc.keepassxc",
        "com.apple.securityagent",
        "com.apple.localauthentication.uiagent",
    ]

    static let incognitoTitleMarkers: [String] = [
        "incognito",
        "private browsing",
        "inprivate",
        "无痕",
        "无痕式",
        "私密浏览",
    ]

    enum Decision: Equatable, Sendable {
        case allow
        case block(reason: String)
    }

    static func evaluate(
        bundleID: String,
        windowTitle: String,
        secureInputActive: Bool,
        userExcludedBundles: [String]
    ) -> Decision {
        if secureInputActive {
            return .block(reason: "secure_input")
        }
        let loweredBundle = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !loweredBundle.isEmpty && builtinExcludedBundles.contains(loweredBundle) {
            return .block(reason: "builtin_excluded_app")
        }
        if !loweredBundle.isEmpty {
            for entry in userExcludedBundles {
                if entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == loweredBundle {
                    return .block(reason: "user_excluded_app")
                }
            }
        }
        let loweredTitle = windowTitle.lowercased()
        if !loweredTitle.isEmpty {
            for marker in incognitoTitleMarkers where loweredTitle.contains(marker) {
                return .block(reason: "incognito_window")
            }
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
        var bits: UInt64 = 0
        var shift: UInt64 = 0
        for row in 0..<height {
            let base = row * width
            for col in 0..<(width - 1) {
                if luma9x8[base + col] > luma9x8[base + col + 1] {
                    bits |= (UInt64(1) << shift)
                }
                shift += 1
            }
        }
        return bits
    }

    static func hash(cgImage: CGImage) -> UInt64? {
        var buffer = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let rendered: Bool = buffer.withUnsafeMutableBytes { raw in
            guard let baseAddress = raw.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return false
            }
            context.interpolationQuality = .low
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }
        return hash(luma9x8: buffer)
    }

    static func hammingDistance(_ lhs: UInt64, _ rhs: UInt64) -> Int {
        (lhs ^ rhs).nonzeroBitCount
    }

    static func isDuplicate(_ lhs: UInt64, _ rhs: UInt64, maxDistance: Int = 4) -> Bool {
        hammingDistance(lhs, rhs) <= maxDistance
    }

    static func hexString(_ value: UInt64) -> String {
        String(format: "%016llx", value)
    }
}

/// Power and user activity state evaluated before every screen capture attempt.
struct ScreenPowerSnapshot: Equatable, Sendable {
    let isOnACPower: Bool
    let isLowPowerMode: Bool
    let batteryPercent: Int?
    let hidIdleSeconds: Double
    let isScreenLocked: Bool

    init(
        isOnACPower: Bool,
        isLowPowerMode: Bool,
        batteryPercent: Int?,
        hidIdleSeconds: Double,
        isScreenLocked: Bool
    ) {
        self.isOnACPower = isOnACPower
        self.isLowPowerMode = isLowPowerMode
        self.batteryPercent = batteryPercent
        self.hidIdleSeconds = hidIdleSeconds
        self.isScreenLocked = isScreenLocked
    }
}

/// Resolved cadence and capture mode under current power/activity constraints.
struct ScreenThrottleDecision: Equatable, Sendable {
    let shouldCapture: Bool
    let effectiveMode: ScreenCaptureMode
    let debounceSeconds: TimeInterval
    let heartbeatSeconds: TimeInterval
    let minCooldownSeconds: TimeInterval
    let skipReason: String?

    init(
        shouldCapture: Bool,
        effectiveMode: ScreenCaptureMode,
        debounceSeconds: TimeInterval,
        heartbeatSeconds: TimeInterval,
        minCooldownSeconds: TimeInterval,
        skipReason: String?
    ) {
        self.shouldCapture = shouldCapture
        self.effectiveMode = effectiveMode
        self.debounceSeconds = debounceSeconds
        self.heartbeatSeconds = heartbeatSeconds
        self.minCooldownSeconds = minCooldownSeconds
        self.skipReason = skipReason
    }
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

    static func evaluate(config: DesktopScreenConfig, power: ScreenPowerSnapshot) -> ScreenThrottleDecision {
        let baseMode = config.effectiveMode
        if baseMode == .off {
            return ScreenThrottleDecision(
                shouldCapture: false,
                effectiveMode: .off,
                debounceSeconds: acDebounceSeconds,
                heartbeatSeconds: acHeartbeatSeconds,
                minCooldownSeconds: acCooldownSeconds,
                skipReason: "disabled"
            )
        }
        if power.isScreenLocked {
            return ScreenThrottleDecision(
                shouldCapture: false,
                effectiveMode: .off,
                debounceSeconds: acDebounceSeconds,
                heartbeatSeconds: acHeartbeatSeconds,
                minCooldownSeconds: acCooldownSeconds,
                skipReason: "screen_locked"
            )
        }
        if power.hidIdleSeconds >= idleSkipSeconds {
            return ScreenThrottleDecision(
                shouldCapture: false,
                effectiveMode: .off,
                debounceSeconds: acDebounceSeconds,
                heartbeatSeconds: acHeartbeatSeconds,
                minCooldownSeconds: acCooldownSeconds,
                skipReason: "hid_idle"
            )
        }

        let debounce = power.isOnACPower ? acDebounceSeconds : batteryDebounceSeconds
        let heartbeat = power.isOnACPower ? acHeartbeatSeconds : batteryHeartbeatSeconds
        let cooldown = power.isOnACPower ? acCooldownSeconds : batteryCooldownSeconds

        let lowBatteryOnDC = !power.isOnACPower && (power.batteryPercent ?? 100) < 20
        let mode: ScreenCaptureMode
        if baseMode == .full && (power.isLowPowerMode || lowBatteryOnDC) {
            mode = .metadataOnly
        } else {
            mode = baseMode
        }

        return ScreenThrottleDecision(
            shouldCapture: true,
            effectiveMode: mode,
            debounceSeconds: debounce,
            heartbeatSeconds: heartbeat,
            minCooldownSeconds: cooldown,
            skipReason: nil
        )
    }
}

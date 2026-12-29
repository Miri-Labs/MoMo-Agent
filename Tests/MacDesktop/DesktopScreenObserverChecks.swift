import CoreGraphics
import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func makeGradientCGImage(width: Int, height: Int, inverted: Bool) -> CGImage {
    var pixels = [UInt8](repeating: 0, count: width * height)
    for y in 0..<height {
        for x in 0..<width {
            let val = UInt8((x * 255) / max(1, width - 1))
            pixels[y * width + x] = inverted ? (255 &- val) : val
        }
    }
    let colorSpace = CGColorSpaceCreateDeviceGray()
    let data = Data(pixels)
    let provider = CGDataProvider(data: data as CFData)!
    return CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 8,
        bytesPerRow: width,
        space: colorSpace,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    )!
}

@main
struct DesktopScreenObserverChecks {
    static func main() throws {
        // 1. Codable parity with Python `/v1/streams/screen/config`
        let pythonJSON = """
        {
          "enabled": true,
          "mode": "metadata_only",
          "keyframe_retention_hours": 24,
          "keyframe_max_mb": 200,
          "default_egress_policy": "local_only",
          "excluded_apps": ["com.example.bank"],
          "local_only_apps": ["com.tencent.xinWeChat"],
          "effective_mode": "metadata_only"
        }
        """
        let decoded = try JSONDecoder().decode(DesktopScreenConfig.self, from: Data(pythonJSON.utf8))
        expect(decoded.enabled == true, "enabled should decode true")
        expect(decoded.mode == .metadataOnly, "mode should decode metadata_only")
        expect(decoded.effectiveMode == .metadataOnly, "effectiveMode should reflect mode when enabled")
        expect(decoded.keyframeRetentionHours == 24, "retention hours mismatch")
        expect(decoded.keyframeMaxMB == 200, "max MB mismatch")
        expect(decoded.defaultEgressPolicy == .localOnly, "egress policy mismatch")
        expect(decoded.excludedApps == ["com.example.bank"], "excluded_apps mismatch")
        expect(decoded.localOnlyApps == ["com.tencent.xinWeChat"], "local_only_apps mismatch")

        let roundtripData = try JSONEncoder().encode(decoded)
        let roundtripObj = try JSONSerialization.jsonObject(with: roundtripData) as? [String: Any]
        expect(roundtripObj?["keyframe_retention_hours"] as? Int == 24, "snake_case encoding mismatch")
        expect(roundtripObj?["default_egress_policy"] as? String == "local_only", "egress snake_case mismatch")

        // Clamping invariants
        let extreme = DesktopScreenConfig(
            enabled: false,
            mode: .full,
            keyframeRetentionHours: 999,
            keyframeMaxMB: -10,
            defaultEgressPolicy: .redactedCloudOK,
            excludedApps: ["  com.b.app ", "com.a.app", "com.a.app", ""],
            localOnlyApps: []
        ).clamped()
        expect(extreme.effectiveMode == .off, "disabled config must have effectiveMode == .off")
        expect(extreme.keyframeRetentionHours == 168, "retention hours should clamp at 168")
        expect(extreme.keyframeMaxMB == 0, "max MB should clamp at 0")
        expect(extreme.excludedApps == ["com.a.app", "com.b.app"], "excludedApps should dedupe and sort")

        // 2. Privacy firewall: non-overridable password managers, secure input, incognito, user blacklist
        expect(
            ScreenPrivacyFirewall.evaluate(
                bundleID: "com.1password.1password",
                windowTitle: "Vault",
                secureInputActive: false,
                userExcludedBundles: []
            ) == .block(reason: "builtin_excluded_app"),
            "1Password must always be blocked"
        )
        expect(
            ScreenPrivacyFirewall.evaluate(
                bundleID: "com.apple.Passwords",
                windowTitle: "All",
                secureInputActive: false,
                userExcludedBundles: []
            ) == .block(reason: "builtin_excluded_app"),
            "Apple Passwords app must always be blocked"
        )
        expect(
            ScreenPrivacyFirewall.evaluate(
                bundleID: "com.apple.Safari",
                windowTitle: "Private Browsing — Bank",
                secureInputActive: false,
                userExcludedBundles: []
            ) == .block(reason: "incognito_window"),
            "Private Browsing must be blocked"
        )
        expect(
            ScreenPrivacyFirewall.evaluate(
                bundleID: "com.google.Chrome",
                windowTitle: "搜索 - 无痕式窗口",
                secureInputActive: false,
                userExcludedBundles: []
            ) == .block(reason: "incognito_window"),
            "Chinese incognito marker must be blocked"
        )
        expect(
            ScreenPrivacyFirewall.evaluate(
                bundleID: "com.microsoft.VSCode",
                windowTitle: "main.py",
                secureInputActive: true,
                userExcludedBundles: []
            ) == .block(reason: "secure_input"),
            "SecureInput must block capture even in IDE"
        )
        expect(
            ScreenPrivacyFirewall.evaluate(
                bundleID: "com.custom.SecretApp",
                windowTitle: "Home",
                secureInputActive: false,
                userExcludedBundles: ["com.custom.secretapp"]
            ) == .block(reason: "user_excluded_app"),
            "User excluded bundle ID match must be case-insensitive"
        )
        expect(
            ScreenPrivacyFirewall.evaluate(
                bundleID: "com.microsoft.VSCode",
                windowTitle: "stream_store.py — MoMo",
                secureInputActive: false,
                userExcludedBundles: []
            ) == .allow,
            "Normal IDE window should be allowed"
        )

        // 3. Perceptual dHash determinism, identical/similar match, and opposite-gradient distance
        let imgA = makeGradientCGImage(width: 64, height: 48, inverted: false)
        let imgB = makeGradientCGImage(width: 64, height: 48, inverted: true)
        guard let hA = PerceptualDHash.hash(cgImage: imgA),
              let hB = PerceptualDHash.hash(cgImage: imgB) else {
            expect(false, "PerceptualDHash.hash(cgImage:) returned nil")
            return
        }
        expect(PerceptualDHash.hammingDistance(hA, hA) == 0, "identical image distance must be 0")
        expect(PerceptualDHash.isDuplicate(hA, hA, maxDistance: 4), "identical image must be duplicate")
        expect(PerceptualDHash.hammingDistance(hA, hB) >= 32, "inverted gradient should have large Hamming distance")
        expect(!PerceptualDHash.isDuplicate(hA, hB, maxDistance: 4), "inverted gradient must not be duplicate")
        expect(PerceptualDHash.hexString(hA).count == 16, "dhash hex must be 16 chars")

        // 4. Power & activity throttling policy
        let enabledFull = DesktopScreenConfig(enabled: true, mode: .full)
        let acDecision = ScreenThrottlePolicy.evaluate(
            config: enabledFull,
            power: ScreenPowerSnapshot(isOnACPower: true, isLowPowerMode: false, batteryPercent: 100, hidIdleSeconds: 2.0, isScreenLocked: false)
        )
        expect(acDecision.shouldCapture && acDecision.effectiveMode == .full, "AC active should run full mode")
        expect(acDecision.debounceSeconds == 2.5 && acDecision.heartbeatSeconds == 45.0, "AC cadence mismatch")

        let dcDecision = ScreenThrottlePolicy.evaluate(
            config: enabledFull,
            power: ScreenPowerSnapshot(isOnACPower: false, isLowPowerMode: false, batteryPercent: 65, hidIdleSeconds: 5.0, isScreenLocked: false)
        )
        expect(dcDecision.shouldCapture && dcDecision.effectiveMode == .full, "Healthy battery should run full mode with slower cadence")
        expect(dcDecision.debounceSeconds == 4.0 && dcDecision.heartbeatSeconds == 90.0, "Battery cadence mismatch")

        let lowBattDecision = ScreenThrottlePolicy.evaluate(
            config: enabledFull,
            power: ScreenPowerSnapshot(isOnACPower: false, isLowPowerMode: false, batteryPercent: 15, hidIdleSeconds: 1.0, isScreenLocked: false)
        )
        expect(lowBattDecision.shouldCapture && lowBattDecision.effectiveMode == .metadataOnly, "<20% battery should degrade to metadataOnly")

        let lowPowerDecision = ScreenThrottlePolicy.evaluate(
            config: enabledFull,
            power: ScreenPowerSnapshot(isOnACPower: true, isLowPowerMode: true, batteryPercent: 80, hidIdleSeconds: 1.0, isScreenLocked: false)
        )
        expect(lowPowerDecision.shouldCapture && lowPowerDecision.effectiveMode == .metadataOnly, "Low Power Mode should degrade to metadataOnly")

        let idleDecision = ScreenThrottlePolicy.evaluate(
            config: enabledFull,
            power: ScreenPowerSnapshot(isOnACPower: true, isLowPowerMode: false, batteryPercent: 100, hidIdleSeconds: 61.0, isScreenLocked: false)
        )
        expect(!idleDecision.shouldCapture && idleDecision.skipReason == "hid_idle", "HID idle >= 60s must skip capture")

        let lockedDecision = ScreenThrottlePolicy.evaluate(
            config: enabledFull,
            power: ScreenPowerSnapshot(isOnACPower: true, isLowPowerMode: false, batteryPercent: 100, hidIdleSeconds: 0.0, isScreenLocked: true)
        )
        expect(!lockedDecision.shouldCapture && lockedDecision.skipReason == "screen_locked", "Locked screen must skip capture")

        print("DesktopScreenObserverChecks: ALL PASSED")
    }
}

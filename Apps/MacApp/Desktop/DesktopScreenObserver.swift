import AppKit
import ApplicationServices
import Carbon
import Foundation
import ImageIO
import IOKit.ps
import Observation
import ScreenCaptureKit
import UniformTypeIdentifiers
import Vision

/// Passive Mac screen activity observer posting debounced observations to `/v1/streams/screen/observations`.
/// Completely decoupled from interactive remote-control capture and lease ownership.
@MainActor @Observable
final class DesktopScreenObserver {
    var config: DesktopScreenConfig = .default
    var isRunning = false
    var lastError: String?
    var lastCapturedAt: Date?
    var lastBlockedReason: String?
    private(set) var hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()

    @ObservationIgnored private var contextPort: UInt16?
    @ObservationIgnored private var apiKey = ""
    @ObservationIgnored private var dataDirectory: URL?
    @ObservationIgnored private var isScreenLocked = false
    @ObservationIgnored private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var captureInFlight = false
    @ObservationIgnored private var lastObservedKey = ""
    @ObservationIgnored private var lastPostAt: Date = .distantPast
    @ObservationIgnored private var lastDHash: UInt64?

    @ObservationIgnored private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 20
        return URLSession(configuration: cfg)
    }()

    func start(contextPort: UInt16, apiKey: String, dataDirectory: URL) {
        self.contextPort = contextPort
        self.apiKey = apiKey
        self.dataDirectory = dataDirectory
        refreshPermissionState()
        installObserversIfNeeded()
        isRunning = true
        Task { [weak self] in
            await self?.refreshConfig()
            self?.ensureLoopState()
        }
    }

    func refreshPermissionState() {
        let granted = CGPreflightScreenCaptureAccess()
        if hasScreenRecordingPermission != granted {
            hasScreenRecordingPermission = granted
        }
    }

    func stop() {
        isRunning = false
        debounceTask?.cancel(); debounceTask = nil
        tickTask?.cancel(); tickTask = nil
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
    }

    func refreshConfig() async {
        refreshPermissionState()
        guard case .success(let data) = await sendRequest(method: "GET", path: "/v1/streams/screen/config", body: nil),
              let decoded = try? JSONDecoder().decode(DesktopScreenConfig.self, from: data) else { return }
        config = decoded.clamped()
        lastError = nil
        ensureLoopState()
    }

    func updateConfig(_ next: DesktopScreenConfig) async {
        refreshPermissionState()
        let clamped = next.clamped()
        let wasEnabled = config.enabled
        guard let body = try? JSONEncoder().encode(clamped) else { return }
        switch await sendRequest(method: "POST", path: "/v1/streams/screen/config", body: body) {
        case .success(let data):
            guard let decoded = try? JSONDecoder().decode(DesktopScreenConfig.self, from: data) else {
                lastError = "Invalid screen config response"
                return
            }
            config = decoded.clamped()
            lastError = nil
            if wasEnabled && !config.enabled { await flushNow() }
            ensureLoopState()
        case .failure(_, let message):
            lastError = message
        }
    }

    func flushNow() async {
        let body = try? JSONSerialization.data(withJSONObject: ["force": true])
        _ = await sendRequest(method: "POST", path: "/v1/streams/screen/flush", body: body)
    }

    func clearKeyframesNow() async {
        let body = try? JSONSerialization.data(withJSONObject: ["retention_hours": 0, "max_mb": 0])
        switch await sendRequest(method: "POST", path: "/v1/streams/screen/prune", body: body) {
        case .success: lastError = nil
        case .failure(_, let message): lastError = message
        }
    }

    // MARK: - Loop & Notifications

    private func ensureLoopState() {
        guard isRunning, config.effectiveMode != .off else {
            debounceTask?.cancel(); debounceTask = nil
            tickTask?.cancel(); tickTask = nil
            return
        }
        guard tickTask == nil else { return }
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.evaluateTick(reason: "tick")
                do { try await Task.sleep(for: .milliseconds(2500)) } catch { break }
            }
        }
    }

    private func installObserversIfNeeded() {
        guard observers.isEmpty else { return }
        let ws = NSWorkspace.shared.notificationCenter
        let dist = DistributedNotificationCenter.default()
        let appCenter = NotificationCenter.default
        let bindings: [(NotificationCenter, Notification.Name, @MainActor (DesktopScreenObserver) -> Void)] = [
            (ws, NSWorkspace.didActivateApplicationNotification, { $0.scheduleDebouncedCapture() }),
            (ws, NSWorkspace.screensDidSleepNotification, { obs in obs.isScreenLocked = true; Task { await obs.flushNow() } }),
            (ws, NSWorkspace.screensDidWakeNotification, { $0.isScreenLocked = false }),
            (dist, Notification.Name("com.apple.screenIsLocked"), { obs in obs.isScreenLocked = true; Task { await obs.flushNow() } }),
            (dist, Notification.Name("com.apple.screenIsUnlocked"), { $0.isScreenLocked = false }),
            (appCenter, NSApplication.didBecomeActiveNotification, { $0.refreshPermissionState() }),
        ]
        for (center, name, handler) in bindings {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    handler(self)
                }
            }
            observers.append((center, token))
        }
    }

    private func scheduleDebouncedCapture() {
        guard isRunning, config.effectiveMode != .off else { return }
        let locked = isScreenLocked, currentConfig = config
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            let power = await Task.detached(priority: .utility) { Self.readPowerSnapshot(isScreenLocked: locked) }.value
            let decision = ScreenThrottlePolicy.evaluate(config: currentConfig, power: power)
            guard decision.shouldCapture else { return }
            do { try await Task.sleep(for: .seconds(decision.debounceSeconds)) } catch { return }
            await self?.evaluateTick(reason: "app_switch")
        }
    }

    // MARK: - Capture & HTTP Transport

    private func evaluateTick(reason: String) async {
        guard isRunning, !captureInFlight else { return }
        captureInFlight = true
        defer { captureInFlight = false }

        let locked = isScreenLocked
        let power = await Task.detached(priority: .utility) { Self.readPowerSnapshot(isScreenLocked: locked) }.value
        let throttle = ScreenThrottlePolicy.evaluate(config: config, power: power)
        guard throttle.shouldCapture else {
            lastBlockedReason = throttle.skipReason
            return
        }

        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return }
        let bundleID = frontApp.bundleIdentifier ?? ""
        let appName = frontApp.localizedName ?? bundleID
        let pid = frontApp.processIdentifier
        let axInfo = await Task.detached(priority: .utility) { Self.readFocusedWindowMetadata(pid: pid) }.value

        if case .block(let blockReason) = ScreenPrivacyFirewall.evaluate(
            bundleID: bundleID, windowTitle: axInfo.title,
            secureInputActive: IsSecureEventInputEnabled(), userExcludedBundles: config.excludedApps
        ) {
            lastBlockedReason = blockReason
            return
        }

        let observedKey = "\(bundleID)|\(axInfo.title)|\(axInfo.url)"
        let now = Date()
        let elapsed = now.timeIntervalSince(lastPostAt)
        let contextChanged = observedKey != lastObservedKey
        if (!contextChanged && elapsed < throttle.heartbeatSeconds)
            || (reason != "app_switch" && elapsed < throttle.minCooldownSeconds) {
            return
        }

        var ocrText = "", dhashHex = "", keyframeRelPath = ""
        var nextDHash: UInt64?
        refreshPermissionState()
        var effectiveCaptureMode = (throttle.effectiveMode == .full && hasScreenRecordingPermission) ? "full" : "metadata_only"

        if effectiveCaptureMode == "full" {
            if let image = await Self.captureMainDisplayScreenshot(maxEdge: 1440) {
                if let hash = PerceptualDHash.hash(cgImage: image) {
                    if !contextChanged, let prevHash = lastDHash, PerceptualDHash.isDuplicate(hash, prevHash) {
                        lastPostAt = now
                        return
                    }
                    nextDHash = hash
                    dhashHex = PerceptualDHash.hexString(hash)
                }
                ocrText = await Self.recognizeText(in: image)
                if config.keyframeRetentionHours > 0, let root = dataDirectory {
                    keyframeRelPath = await Self.saveKeyframeJPEG(image: image, dataDirectory: root, now: now) ?? ""
                }
            } else {
                effectiveCaptureMode = "metadata_only"
            }
        }

        let payload: [String: Any] = [
            "captured_at": now.timeIntervalSince1970,
            "timezone_offset": TimeZone.current.secondsFromGMT(for: now),
            "app_bundle": bundleID, "app_name": appName, "window_title": axInfo.title, "url": axInfo.url,
            "ocr_text": ocrText, "dhash": dhashHex, "keyframe_ref": keyframeRelPath,
            "capture_mode": effectiveCaptureMode, "secure_input": false, "is_private_window": false, "trigger": reason,
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return }

        var delivered = false
        for attempt in 0..<3 {
            switch await sendRequest(method: "POST", path: "/v1/streams/screen/observations", body: body) {
            case .success:
                delivered = true
            case .failure(let status, let message):
                lastError = message
                if let status, (400..<500).contains(status) { break }
                if attempt < 2 { try? await Task.sleep(for: .milliseconds(400 * (attempt + 1))) }
                continue
            }
            break
        }

        if delivered {
            lastObservedKey = observedKey
            if let nextDHash { lastDHash = nextDHash }
            lastPostAt = now
            lastCapturedAt = now
            lastBlockedReason = nil
            lastError = nil
        } else if !keyframeRelPath.isEmpty, let root = dataDirectory {
            try? FileManager.default.removeItem(at: root.appendingPathComponent("screen_frames").appendingPathComponent(keyframeRelPath))
        }
    }

    private enum RequestOutcome { case success(Data), failure(status: Int?, message: String) }

    private func sendRequest(method: String, path: String, body: Data?) async -> RequestOutcome {
        guard let port = contextPort, !apiKey.isEmpty, let url = URL(string: "http://127.0.0.1:\(port)\(path)") else {
            return .failure(status: nil, message: "Context service is not ready")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return .failure(status: nil, message: "Invalid HTTP response") }
            if (200..<300).contains(http.statusCode) { return .success(data) }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let err = obj["error"] as? [String: Any],
               let msg = err["message"] as? String, !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .failure(status: http.statusCode, message: msg)
            }
            return .failure(status: http.statusCode, message: "HTTP \(http.statusCode)")
        } catch {
            return .failure(status: nil, message: error.localizedDescription)
        }
    }

    // MARK: - System Sensors & Local Processing

    private struct WindowMetadata: Sendable { let title: String; let url: String }

    nonisolated private static func readFocusedWindowMetadata(pid: pid_t) -> WindowMetadata {
        guard AXIsProcessTrusted() else { return WindowMetadata(title: "", url: "") }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.5)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
              let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            return WindowMetadata(title: "", url: "")
        }
        let winEl = focusedRef as! AXUIElement
        var titleRef: CFTypeRef?, urlRef: CFTypeRef?
        let title = (AXUIElementCopyAttributeValue(winEl, kAXTitleAttribute as CFString, &titleRef) == .success ? titleRef as? String : nil) ?? ""
        let rawURL = (AXUIElementCopyAttributeValue(winEl, kAXDocumentAttribute as CFString, &urlRef) == .success ? urlRef as? String : nil) ?? ""
        let url = (rawURL.hasPrefix("http://") || rawURL.hasPrefix("https://")) ? rawURL : ""
        return WindowMetadata(title: title, url: url)
    }

    nonisolated private static func readPowerSnapshot(isScreenLocked: Bool) -> ScreenPowerSnapshot {
        let anyInput = CGEventType(rawValue: ~0) ?? .mouseMoved
        let hidIdle = max(0.0, CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput))
        var isOnAC = true, batteryPercent: Int? = nil
        if let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef],
           let first = list.first,
           let desc = IOPSGetPowerSourceDescription(blob, first)?.takeUnretainedValue() as? [String: Any] {
            if let state = desc[kIOPSPowerSourceStateKey as String] as? String { isOnAC = (state == (kIOPSACPowerValue as String)) }
            if let cur = desc[kIOPSCurrentCapacityKey as String] as? Int, let cap = desc[kIOPSMaxCapacityKey as String] as? Int, cap > 0 {
                batteryPercent = Int((Double(cur) / Double(cap)) * 100.0)
            }
        }
        return ScreenPowerSnapshot(
            isOnACPower: isOnAC, isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            batteryPercent: batteryPercent, hidIdleSeconds: hidIdle, isScreenLocked: isScreenLocked
        )
    }

    nonisolated private static func captureMainDisplayScreenshot(maxEdge: Int) async -> CGImage? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else { return nil }
            let cfg = SCStreamConfiguration()
            let scale = min(1.0, Double(maxEdge) / Double(max(1, max(display.width, display.height))))
            cfg.width = max(1, Int(Double(display.width) * scale))
            cfg.height = max(1, Int(Double(display.height) * scale))
            cfg.showsCursor = false
            return try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg)
        } catch { return nil }
    }

    nonisolated private static func recognizeText(in image: CGImage) async -> String {
        await Task.detached(priority: .utility) {
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.recognitionLanguages = ["zh-Hans", "en-US"]
            req.usesLanguageCorrection = true
            guard (try? VNImageRequestHandler(cgImage: image, options: [:]).perform([req])) != nil else { return "" }
            return (req.results ?? []).compactMap {
                let s = $0.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return s.isEmpty ? nil : s
            }.joined(separator: "\n")
        }.value
    }

    nonisolated private static func saveKeyframeJPEG(image: CGImage, dataDirectory: URL, now: Date) async -> String? {
        await Task.detached(priority: .utility) {
            let scaled = scaleImage(image, maxEdge: 1280) ?? image
            let fmt = DateFormatter()
            fmt.calendar = Calendar(identifier: .gregorian)
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = "yyyy-MM-dd"
            let dayDir = fmt.string(from: now)
            let fileName = "\(UUID().uuidString.lowercased()).jpg"
            let root = dataDirectory.appendingPathComponent("screen_frames", isDirectory: true)
            let targetDir = root.appendingPathComponent(dayDir, isDirectory: true)
            guard (try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)) != nil else { return nil }
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            let destURL = targetDir.appendingPathComponent(fileName)
            guard let dest = CGImageDestinationCreateWithURL(destURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(dest, scaled, [kCGImageDestinationLossyCompressionQuality: 0.65] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { return nil }
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destURL.path)
            return "\(dayDir)/\(fileName)"
        }.value
    }

    nonisolated private static func scaleImage(_ image: CGImage, maxEdge: Int) -> CGImage? {
        let maxDim = max(image.width, image.height)
        guard maxDim > maxEdge, maxDim > 0 else { return image }
        let scale = Double(maxEdge) / Double(maxDim)
        let w = max(1, Int(Double(image.width) * scale)), h = max(1, Int(Double(image.height) * scale))
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }
}

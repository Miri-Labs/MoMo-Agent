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

/// Passive Mac screen activity observer that captures event-driven observations and posts them
/// into the unified local media stream (`/v1/streams/screen/observations`).
///
/// Completely decoupled from interactive remote-control capture and lease ownership.
@MainActor @Observable
final class DesktopScreenObserver {
    var config: DesktopScreenConfig = .default
    var isRunning = false
    var lastError: String?
    var lastCapturedAt: Date?
    var lastBlockedReason: String?

    var hasScreenRecordingPermission: Bool { CGPreflightScreenCaptureAccess() }

    @ObservationIgnored private var contextPort: UInt16?
    @ObservationIgnored private var apiKey: String = ""
    @ObservationIgnored private var dataDirectory: URL?
    @ObservationIgnored private var isScreenLocked = false

    @ObservationIgnored private var workspaceObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var distributedObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var captureInFlight = false

    @ObservationIgnored private var lastObservedKey: String = ""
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
        loadLocalConfigIfPresent()
        installObserversIfNeeded()
        isRunning = true

        Task { [weak self] in
            await self?.refreshConfig()
            self?.ensureLoopState()
        }
    }

    func stop() {
        isRunning = false
        debounceTask?.cancel()
        debounceTask = nil
        tickTask?.cancel()
        tickTask = nil
        removeObservers()
    }

    func refreshConfig() async {
        loadLocalConfigIfPresent()
        guard let url = endpointURL(path: "/v1/streams/screen/config"), !apiKey.isEmpty else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return }
            let decoded = try JSONDecoder().decode(DesktopScreenConfig.self, from: data)
            config = decoded.clamped()
            lastError = nil
            ensureLoopState()
        } catch {
            // Keep local config if context_server is still warming up.
        }
    }

    func updateConfig(_ next: DesktopScreenConfig) async {
        let clamped = next.clamped()
        let wasEnabled = config.enabled
        do {
            if let url = endpointURL(path: "/v1/streams/screen/config"), !apiKey.isEmpty {
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONEncoder().encode(clamped)
                let (data, resp) = try await session.data(for: req)
                guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    lastError = Self.extractErrorMessage(from: data, fallback: "HTTP \(status)")
                    return
                }
                let decoded = try JSONDecoder().decode(DesktopScreenConfig.self, from: data)
                config = decoded.clamped()
                lastError = nil
            } else {
                try persistLocalConfig(clamped)
                config = clamped
                lastError = nil
            }
            if wasEnabled && !config.enabled {
                await flushNow()
            }
            ensureLoopState()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func flushNow() async {
        _ = await postSimpleJSON(path: "/v1/streams/screen/flush", body: ["force": true], recordError: false)
    }

    func clearKeyframesNow() async {
        _ = await postSimpleJSON(path: "/v1/streams/screen/prune", body: ["retention_hours": 0, "max_mb": 0], recordError: true)
    }

    // MARK: - Loop & Notifications

    private func ensureLoopState() {
        guard isRunning, config.effectiveMode != .off else {
            debounceTask?.cancel()
            debounceTask = nil
            tickTask?.cancel()
            tickTask = nil
            return
        }
        if tickTask == nil {
            tickTask = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.evaluateTick(reason: "tick")
                    do {
                        try await Task.sleep(for: .milliseconds(2500))
                    } catch {
                        break
                    }
                }
            }
        }
    }

    private func installObserversIfNeeded() {
        guard workspaceObservers.isEmpty else { return }
        let wsCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleDebouncedCapture()
                }
            }
        )
        workspaceObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isScreenLocked = true
                    await self?.flushNow()
                }
            }
        )
        workspaceObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isScreenLocked = false
                }
            }
        )

        let distCenter = DistributedNotificationCenter.default()
        distributedObservers.append(
            distCenter.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isScreenLocked = true
                    await self?.flushNow()
                }
            }
        )
        distributedObservers.append(
            distCenter.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isScreenLocked = false
                }
            }
        )
    }

    private func removeObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers { wsCenter.removeObserver(token) }
        workspaceObservers.removeAll()
        let distCenter = DistributedNotificationCenter.default()
        for token in distributedObservers { distCenter.removeObserver(token) }
        distributedObservers.removeAll()
    }

    private func scheduleDebouncedCapture() {
        guard isRunning, config.effectiveMode != .off else { return }
        let locked = isScreenLocked
        let currentConfig = config
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            let power = await Task.detached(priority: .utility) {
                Self.readPowerSnapshot(isScreenLocked: locked)
            }.value
            let decision = ScreenThrottlePolicy.evaluate(config: currentConfig, power: power)
            guard decision.shouldCapture else { return }
            do {
                try await Task.sleep(for: .seconds(decision.debounceSeconds))
            } catch {
                return
            }
            await self?.evaluateTick(reason: "app_switch")
        }
    }

    // MARK: - Capture & Processing

    private func evaluateTick(reason: String) async {
        guard isRunning, !captureInFlight else { return }
        captureInFlight = true
        defer { captureInFlight = false }

        let locked = isScreenLocked
        let power = await Task.detached(priority: .utility) {
            Self.readPowerSnapshot(isScreenLocked: locked)
        }.value
        let throttle = ScreenThrottlePolicy.evaluate(config: config, power: power)
        guard throttle.shouldCapture else {
            lastBlockedReason = throttle.skipReason
            return
        }

        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return }
        let bundleID = frontApp.bundleIdentifier ?? ""
        let appName = frontApp.localizedName ?? bundleID
        let pid = frontApp.processIdentifier
        let axInfo = await Task.detached(priority: .utility) {
            Self.readFocusedWindowMetadata(pid: pid)
        }.value

        let secureInput = IsSecureEventInputEnabled()
        let fw = ScreenPrivacyFirewall.evaluate(
            bundleID: bundleID,
            windowTitle: axInfo.title,
            secureInputActive: secureInput,
            userExcludedBundles: config.excludedApps
        )
        if case .block(let blockReason) = fw {
            lastBlockedReason = blockReason
            return
        }

        let observedKey = "\(bundleID)|\(axInfo.title)|\(axInfo.url)"
        let now = Date()
        let elapsed = now.timeIntervalSince(lastPostAt)
        let contextChanged = observedKey != lastObservedKey

        if !contextChanged && elapsed < throttle.heartbeatSeconds {
            return
        }
        if reason != "app_switch" && elapsed < throttle.minCooldownSeconds {
            return
        }

        let canCapturePixels = throttle.effectiveMode == .full && hasScreenRecordingPermission
        var ocrText = ""
        var dhashHex = ""
        var keyframeRelPath = ""
        var effectiveCaptureMode = canCapturePixels ? "full" : "metadata_only"

        if canCapturePixels {
            if let image = await Self.captureMainDisplayScreenshot(maxEdge: 1440) {
                if let hash = PerceptualDHash.hash(cgImage: image) {
                    if !contextChanged, let prevHash = lastDHash, PerceptualDHash.isDuplicate(hash, prevHash) {
                        lastPostAt = now
                        return
                    }
                    lastDHash = hash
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
            "app_bundle": bundleID,
            "app_name": appName,
            "window_title": axInfo.title,
            "url": axInfo.url,
            "ocr_text": ocrText,
            "dhash": dhashHex,
            "keyframe_ref": keyframeRelPath,
            "capture_mode": effectiveCaptureMode,
            "secure_input": false,
            "is_private_window": false,
            "trigger": reason,
        ]

        if await postObservationWithRetry(payload: payload) {
            lastObservedKey = observedKey
            lastPostAt = now
            lastCapturedAt = now
            lastBlockedReason = nil
            lastError = nil
        } else if !keyframeRelPath.isEmpty, let root = dataDirectory {
            let orphan = root.appendingPathComponent("screen_frames").appendingPathComponent(keyframeRelPath)
            try? FileManager.default.removeItem(at: orphan)
        }
    }

    private func postObservationWithRetry(payload: [String: Any]) async -> Bool {
        guard let url = endpointURL(path: "/v1/streams/screen/observations"), !apiKey.isEmpty else { return false }
        guard let body = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return false }
        for attempt in 0..<3 {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            do {
                let (_, resp) = try await session.data(for: req)
                if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                    return true
                }
                if let http = resp as? HTTPURLResponse, (400..<500).contains(http.statusCode) {
                    lastError = "HTTP \(http.statusCode)"
                    return false
                }
            } catch {
                lastError = error.localizedDescription
            }
            if attempt < 2 {
                try? await Task.sleep(for: .milliseconds(400 * (attempt + 1)))
            }
        }
        return false
    }

    private func postSimpleJSON(path: String, body: [String: Any], recordError: Bool) async -> Bool {
        guard let url = endpointURL(path: path), !apiKey.isEmpty else {
            if recordError {
                lastError = "Context service is not ready"
            }
            return false
        }
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: []) else {
            if recordError {
                lastError = "Failed to encode request"
            }
            return false
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        do {
            let (respData, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                if recordError {
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    lastError = Self.extractErrorMessage(from: respData, fallback: "HTTP \(status)")
                }
                return false
            }
            if recordError {
                lastError = nil
            }
            return true
        } catch {
            if recordError {
                lastError = error.localizedDescription
            }
            return false
        }
    }

    nonisolated private static func extractErrorMessage(from data: Data, fallback: String) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = obj["error"] as? [String: Any],
           let msg = err["message"] as? String,
           !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return msg
        }
        return fallback
    }

    private func endpointURL(path: String) -> URL? {
        guard let port = contextPort else { return nil }
        return URL(string: "http://127.0.0.1:\(port)\(path)")
    }

    private func localConfigFile() -> URL? {
        dataDirectory?.appendingPathComponent("screen/config.json")
    }

    private func loadLocalConfigIfPresent() {
        guard let file = localConfigFile(),
              let data = try? Data(contentsOf: file),
              let decoded = try? JSONDecoder().decode(DesktopScreenConfig.self, from: data) else {
            return
        }
        config = decoded.clamped()
    }

    private func persistLocalConfig(_ cfg: DesktopScreenConfig) throws {
        guard let file = localConfigFile() else {
            throw NSError(
                domain: "DesktopScreenObserver",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Screen config directory is not initialized"]
            )
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(cfg)
        try data.write(to: file, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    // MARK: - System Sensors & Local Processing

    private struct WindowMetadata: Sendable {
        let title: String
        let url: String
    }

    nonisolated private static func readFocusedWindowMetadata(pid: pid_t) -> WindowMetadata {
        guard AXIsProcessTrusted() else { return WindowMetadata(title: "", url: "") }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.5)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
              let focusedRef,
              CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            return WindowMetadata(title: "", url: "")
        }
        let windowElement = focusedRef as! AXUIElement
        var titleRef: CFTypeRef?
        let title: String
        if AXUIElementCopyAttributeValue(windowElement, kAXTitleAttribute as CFString, &titleRef) == .success,
           let value = titleRef as? String {
            title = value
        } else {
            title = ""
        }

        var urlRef: CFTypeRef?
        let url: String
        if AXUIElementCopyAttributeValue(windowElement, kAXDocumentAttribute as CFString, &urlRef) == .success,
           let value = urlRef as? String,
           value.hasPrefix("http://") || value.hasPrefix("https://") {
            url = value
        } else {
            url = ""
        }
        return WindowMetadata(title: title, url: url)
    }

    nonisolated private static func readPowerSnapshot(isScreenLocked: Bool) -> ScreenPowerSnapshot {
        let anyInput = CGEventType(rawValue: ~0) ?? .mouseMoved
        let hidIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

        var isOnAC = true
        var batteryPercent: Int? = nil
        if let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] {
            for ps in list {
                guard let desc = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any] else {
                    continue
                }
                if let state = desc[kIOPSPowerSourceStateKey as String] as? String {
                    isOnAC = (state == (kIOPSACPowerValue as String))
                }
                if let cur = desc[kIOPSCurrentCapacityKey as String] as? Int,
                   let maxCap = desc[kIOPSMaxCapacityKey as String] as? Int,
                   maxCap > 0 {
                    batteryPercent = Int((Double(cur) / Double(maxCap)) * 100.0)
                }
                break
            }
        }
        return ScreenPowerSnapshot(
            isOnACPower: isOnAC,
            isLowPowerMode: lowPower,
            batteryPercent: batteryPercent,
            hidIdleSeconds: max(0.0, hidIdle),
            isScreenLocked: isScreenLocked
        )
    }

    nonisolated private static func captureMainDisplayScreenshot(maxEdge: Int) async -> CGImage? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let mainID = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
                return nil
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let cfg = SCStreamConfiguration()
            let scale = min(1.0, Double(maxEdge) / Double(max(1, max(display.width, display.height))))
            cfg.width = max(1, Int(Double(display.width) * scale))
            cfg.height = max(1, Int(Double(display.height) * scale))
            cfg.showsCursor = false
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        } catch {
            return nil
        }
    }

    nonisolated private static func recognizeText(in image: CGImage) async -> String {
        await Task.detached(priority: .utility) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            do {
                try handler.perform([request])
            } catch {
                return ""
            }
            let observations = request.results ?? []
            var lines: [String] = []
            lines.reserveCapacity(observations.count)
            for obs in observations {
                if let top = obs.topCandidates(1).first {
                    let trimmed = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        lines.append(trimmed)
                    }
                }
            }
            return lines.joined(separator: "\n")
        }.value
    }

    nonisolated private static func saveKeyframeJPEG(image: CGImage, dataDirectory: URL, now: Date) async -> String? {
        await Task.detached(priority: .utility) {
            let scaled = scaleImage(image, maxEdge: 1280) ?? image
            let formatter = DateFormatter()
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd"
            let dayDir = formatter.string(from: now)
            let fileName = "\(UUID().uuidString.lowercased()).jpg"
            let relPath = "\(dayDir)/\(fileName)"
            let root = dataDirectory.appendingPathComponent("screen_frames", isDirectory: true)
            let targetDir = root.appendingPathComponent(dayDir, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
                let destURL = targetDir.appendingPathComponent(fileName)
                guard let dest = CGImageDestinationCreateWithURL(destURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
                    return nil
                }
                let opts = [kCGImageDestinationLossyCompressionQuality: 0.65] as CFDictionary
                CGImageDestinationAddImage(dest, scaled, opts)
                guard CGImageDestinationFinalize(dest) else { return nil }
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destURL.path)
                return relPath
            } catch {
                return nil
            }
        }.value
    }

    nonisolated private static func scaleImage(_ image: CGImage, maxEdge: Int) -> CGImage? {
        let maxDim = max(image.width, image.height)
        guard maxDim > maxEdge, maxDim > 0 else { return image }
        let scale = Double(maxEdge) / Double(maxDim)
        let targetW = max(1, Int(Double(image.width) * scale))
        let targetH = max(1, Int(Double(image.height) * scale))
        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage()
    }
}

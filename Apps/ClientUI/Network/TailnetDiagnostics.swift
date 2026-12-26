import Foundation
import OSLog
import MoMoAgentClient

/// Bounded, local timing evidence. Never stores addresses, credentials or message content.
final class TailnetDiagnostics: @unchecked Sendable {
    static let attemptHeader = "X-MoMo-Connection-Attempt"

    private let queue = DispatchQueue(label: "app.momoagent.tailnet-diagnostics", qos: .utility)
    private let file: URL
    private var target: String?
    private var routes: [[String: Any]] = []
    private var requests: [[String: Any]] = []
    private var chat: [[String: Any]] = []
    private var link: [[String: Any]] = []
    private var latest: [String: [String: Any]] = [:]
    private var lastFailure: [String: Any]?
    private var needsRestore = true
    private var scheduled = false
    private var dirty = false

    init(directory: URL) {
        file = directory.appendingPathComponent("network-timing.json")
        queue.async { self.restore() }
    }

    func observePeer(_ host: String?) { queue.async { self.target = host } }

    func recordLink(_ stage: String, _ outcome: String, details: [String: String] = [:], error: Error? = nil) {
        let causes = error.map(Self.causes), at = Date().timeIntervalSince1970
        queue.async {
            var entry: [String: Any] = ["stage": stage, "outcome": outcome]
            if !details.isEmpty { entry["details"] = details }
            entry["causes"] = causes
            if var prev = self.latest[stage] {
                prev.removeValue(forKey: "at")
                if NSDictionary(dictionary: prev).isEqual(to: entry) { return }
            }
            entry["at"] = at
            self.latest[stage] = entry
            self.append(&self.link, entry, limit: 160)
        }
    }

    func recordChat(_ operation: StaticString, state: RemoteTaskStore.ConnectionState, error: Error?, retryAt: Date?) {
        let at = Date().timeIntervalSince1970, op = operation.description, stateRaw = state.rawValue
        let retryTs = retryAt?.timeIntervalSince1970
        let (kind, code, domain, causes): (String?, Int?, String?, [[String: String]]?) = {
            guard let error else { return (nil, nil, nil, nil) }
            if case AgentClientError.http(let status, _, _, _) = error { return ("HTTP", status, nil, nil) }
            let ns = error as NSError
            let allowed = [NSURLErrorDomain, NSPOSIXErrorDomain, NSCocoaErrorDomain, "kCFErrorDomainCFNetwork"]
            return (String(reflecting: type(of: error)), ns.code, allowed.contains(ns.domain) ? ns.domain : nil, Self.causes(error))
        }()
        queue.async {
            if kind == nil, !self.needsRestore, self.chat.last?["error"] == nil { return }
            var evidence: [String: Any] = ["link": self.latest]
            evidence["route"] = self.routes.last
            evidence["lastRequestFailure"] = self.lastFailure
            var entry: [String: Any] = ["at": at, "operation": op, "state": stateRaw, "evidence": evidence]
            entry["retryAt"] = retryTs
            if let kind { entry["error"] = kind; entry["code"] = code; entry["causes"] = causes; entry["domain"] = domain }
            if let last = self.chat.last, kind != nil,
               last["state"] as? String == stateRaw, last["operation"] as? String == op,
               last["error"] as? String == kind, last["code"] as? Int == code, last["domain"] as? String == domain {
                entry["lastAt"] = entry["at"]; entry["lastEvidence"] = entry["evidence"]
                entry["evidence"] = last["evidence"]; entry["at"] = last["at"]
                entry["count"] = (last["count"] as? Int ?? 1) + 1
                self.chat.removeLast()
            }
            self.append(&self.chat, entry, limit: 128)
        }
    }

    func recordParsedStatus(backendState: String, healthLines: [String], summary: [[String: String]], hasTarget: Bool) {
        let at = Date().timeIntervalSince1970
        queue.async {
            let states = ["Running", "NeedsLogin", "NeedsMachineAuth", "Starting", "Stopped", "NoState", "InUseOtherUser"]
            let health = Set(healthLines.map { line -> String in
                let t = line.lowercased()
                return t.contains("coordination server") ? "coordination-server"
                    : (t.contains("relay") || t.contains("derp")) ? "relay"
                    : t.contains("logged out") ? "logged-out" : "other"
            }).sorted()
            var obs: [String: Any] = ["backend": states.contains(backendState) ? backendState : "unknown",
                                      "scope": hasTarget ? "pairedPeer" : "activePeers", "peers": summary, "health": health]
            if var prev = self.routes.last {
                prev.removeValue(forKey: "at")
                if NSDictionary(dictionary: prev).isEqual(to: obs) { return }
            }
            obs["at"] = at
            self.append(&self.routes, obs, limit: 48)
        }
    }

    func recordVideo(_ stage: String, statistics: [String: String] = [:]) {
        queue.async {
            self.append(&self.requests, ["at": Date().timeIntervalSince1970, "category": "desktop-video",
                                         "event": stage, "statistics": statistics], limit: 96)
        }
    }

    func recordAttempt(_ request: URLRequest, event: String, http: Int? = nil, lane: TailnetLane? = nil) {
        guard let cat = Self.category(request.url), let attempt = request.value(forHTTPHeaderField: Self.attemptHeader) else { return }
        let at = Date().timeIntervalSince1970
        queue.async {
            var entry: [String: Any] = ["at": at, "category": cat, "attempt": attempt, "event": event]
            entry["status"] = http; entry["lane"] = lane?.rawValue
            self.append(&self.requests, entry, limit: 96)
        }
    }

    func recordFailure(_ error: Error, request: URLRequest?, stage: String = "request") {
        guard let cat = Self.category(request?.url) else { return }
        let causes = Self.causes(error), code = (error as NSError).code
        let attempt = request?.value(forHTTPHeaderField: Self.attemptHeader)
        queue.async {
            var entry: [String: Any] = ["at": Date().timeIntervalSince1970, "category": cat, "event": "failure",
                                        "stage": stage, "errorDomain": causes[0]["domain"]!, "errorCode": code, "causes": causes]
            entry["attempt"] = attempt
            self.lastFailure = entry
            self.append(&self.requests, entry, limit: 96)
        }
    }

    func flushAsync() { queue.async { self.flushLocked() } }
    func flush() { queue.sync { self.flushLocked() } }

    /// Strictly allowlisted snapshot of recent Tailnet route, wake-to-header latency, and link transitions.
    func compactSummary() async -> [String: String] {
        await withCheckedContinuation { cont in
            queue.async {
                self.restore()
                var out: [String: String] = [:]
                if let last = self.routes.last {
                    let backend = last["backend"] as? String ?? "unknown"
                    let peers = (last["peers"] as? [[String: String]] ?? []).map { "\($0["route"] ?? "?"):\($0["online"] ?? "?")" }.joined(separator: ",")
                    out["tailnet_last_route"] = peers.isEmpty ? backend : "\(backend)|\(peers)"
                    if let h = last["health"] as? [String], !h.isEmpty { out["tailnet_health"] = h.joined(separator: ",") }
                }
                if let wake = self.link.last(where: { ($0["stage"] as? String) == "wakeToFirstHeader" }),
                   let d = wake["details"] as? [String: String], let ms = d["ms"] {
                    out["tailnet_last_wake_ms"] = "\(d["category"] ?? "chat"):\(ms)ms"
                }
                let recent = self.link.suffix(12).compactMap { entry -> String? in
                    guard let s = entry["stage"] as? String, let o = entry["outcome"] as? String else { return nil }
                    if let ms = (entry["details"] as? [String: String])?["ms"] { return "\(s):\(o)(\(ms)ms)" }
                    return "\(s):\(o)"
                }
                if !recent.isEmpty { out["tailnet_recent_links"] = String(recent.joined(separator: " -> ").prefix(480)) }
                if let fail = self.lastFailure {
                    out["tailnet_last_failure"] = "\(fail["category"] as? String ?? "?")/\(fail["stage"] as? String ?? "?"):\(fail["errorCode"] as? Int ?? 0)"
                }
                cont.resume(returning: out)
            }
        }
    }

    // MARK: - Static Parsing & Privacy-Safe Summarizers

    static func routeSummary(_ status: [String: Any], target: String?) -> [[String: String]] {
        (status["Peer"] as? [String: [String: Any]] ?? [:]).values.compactMap { peer -> [String: String]? in
            if let target { guard (peer["TailscaleIPs"] as? [String] ?? []).contains(target) else { return nil } }
            else if peer["Active"] as? Bool != true { return nil }
            let active = peer["Active"] as? Bool == true
            let direct = peer["CurAddr"] as? String ?? "", peerRelay = peer["PeerRelay"] as? String ?? "", derp = peer["Relay"] as? String ?? ""
            let route = !active ? "idle" : !direct.isEmpty ? "direct" : !peerRelay.isEmpty ? "peer-relay" : !derp.isEmpty ? "derp" : "unknown"
            var row = ["route": route, "online": peer["Online"] as? Bool == true ? "yes" : "no"]
            if let mapped = peer["InNetworkMap"] as? Bool { row["mapped"] = mapped ? "yes" : "no" }
            return row
        }.sorted { lhs, rhs in
            ["route", "online", "mapped"].map { lhs[$0] ?? "" }.lexicographicallyPrecedes(["route", "online", "mapped"].map { rhs[$0] ?? "" })
        }
    }

    private static let exactCategories: [String: String] = [
        "/momo/v1/conversation/messages": "messages", "/momo/v1/conversation/attachments": "conversation-attachment",
        "/momo/v1/conversation/works": "work-overview", "/momo/v1/scheduled-tasks": "scheduled-tasks",
        "/momo/v1/conversation/runs": "runs", "/momo/v1/conversation/read": "read",
        "/momo/v1/conversation/subscribe": "conversation-events", "/momo/v1/conversation/snapshot": "conversation-snapshot",
        "/momo/v1/conversation/feedback": "conversation-feedback", "/momo/v1/conversation/choices/respond": "choice-respond",
        "/momo/v1/conversation": "conversation", "/momo/v1/memories/learned-preferences": "learned-preferences",
        "/momo/v1/memories/learned-preferences/decide": "learned-preferences-decide",
        "/momo/v1/memories/learned-preferences/edit": "learned-preferences-edit",
        "/momo/v1/memories/learned-preferences/revoke": "learned-preferences-revoke",
        "/momo/v1/briefing/reading": "interest-reading", "/momo/v1/briefing/editions": "today-editions",
        "/momo/v1/briefing/edition": "today-edition", "/momo/v1/model/quota": "model-quota",
        "/momo/v1/diagnostics/upload": "diagnostics-upload", "/v1/capabilities": "capabilities", "/pair/identity": "identity",
        "/context/v1/audio/chunks": "audio-upload", "/context/v1/audio/chunks/batch": "audio-upload-batch",
        "/context/v1/audio/chunks/batch-status": "audio-status", "/context/v1/audio/clip": "audio-clip",
        "/context/v1/life-illustrations/manifest": "sticker-manifest", "/context/v1/audio/stream": "audio-stream",
        "/context/v1/transcription/status": "transcription-status", "/context/v1/voiceprints/profiles": "voiceprint-profiles",
        "/context/v1/voiceprints/guests": "voiceprint-guests", "/context/v1/voiceprints/guests/claim": "voiceprint-guest-claim",
        "/context/v1/voiceprints/guests/dismiss": "voiceprint-guest-dismiss", "/context/v1/summaries": "recording-summaries",
        "/context/v1/summaries/lookup": "recording-summaries", "/context/v1/summaries/completed": "recording-summaries",
        "/context/v1/sources": "sources", "/context/v1/source": "source-text", "/context/v1/source/delta": "source-delta",
        "/context/v1/memories": "memories", "/context/v1/memories/graph": "memory-graph", "/context/v1/health": "health",
        "/context/v1/phone-sources": "phone-sources", "/context/v1/timeline-day-context": "timeline-day-context",
        "/context/v1/device-telemetry": "device-telemetry", "/context/v1/keyboard-diag": "keyboard-diag",
    ]

    static func category(_ url: URL?) -> String? {
        guard let path = url?.path else { return nil }
        if let exact = exactCategories[path] { return exact }
        if path.hasPrefix("/momo/v1/scheduled-tasks/") { return "scheduled-tasks-action" }
        if path.hasPrefix("/momo/v1/briefing/reading/image/") { return "interest-reading-image" }
        if path.hasPrefix("/momo/v1/conversation/attachments/") { return "conversation-attachment" }
        if path.hasPrefix("/desktop/") {
            let last = url?.lastPathComponent ?? ""
            return ["frame", "frames", "status"].contains(last) ? "desktop-" + last : "desktop-control"
        }
        if path.hasPrefix("/pair/requests") { return "pairing" }
        if path.hasPrefix("/v1/runs/"), path.hasSuffix("/events") { return "events" }
        return nil
    }

    /// Extracts a strictly privacy-safe summary from a Go crash dump (never retains IPs, URLs, tokens, paths, or args).
    static func summarizeGoCrashLog(_ raw: String, byteCount: Int? = nil) -> [String: String]? {
        let lines = raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        guard let hi = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
        let headline = sanitizeGoCrashHeadline(lines[hi])
        guard !headline.isEmpty else { return nil }
        var frames: [String] = [], createdBy: String?, inGoroutine = false, i = hi + 1
        while i < lines.count {
            let line = lines[i], trimmed = line.trimmingCharacters(in: .whitespaces)
            if !inGoroutine { inGoroutine = trimmed.hasPrefix("goroutine "); i += 1; continue }
            if trimmed.isEmpty { break }
            let nextLoc = (i + 1 < lines.count && (lines[i + 1].hasPrefix("\t") || lines[i + 1].hasPrefix(" "))) ? sanitizeGoFrameLocation(lines[i + 1]) : ""
            if trimmed.hasPrefix("created by ") {
                let sym = sanitizeGoFrameSymbol(String(trimmed.dropFirst(11)).components(separatedBy: " in goroutine ").first ?? "")
                if !sym.isEmpty { createdBy = nextLoc.isEmpty ? sym : "\(sym)@\(nextLoc)" }
                break
            }
            if !line.hasPrefix("\t") && !line.hasPrefix(" ") && frames.count < 6 {
                let sym = sanitizeGoFrameSymbol(trimmed)
                if !sym.isEmpty { frames.append(nextLoc.isEmpty ? sym : "\(sym)@\(nextLoc)") }
                if !nextLoc.isEmpty { i += 1 }
            }
            i += 1
        }
        var summary = ["headline": headline]
        if !frames.isEmpty { summary["topFrames"] = String(frames.joined(separator: " <- ").prefix(512)) }
        if let createdBy, !createdBy.isEmpty { summary["createdBy"] = String(createdBy.prefix(160)) }
        let total = byteCount ?? raw.utf8.count
        if total > 0 { summary["bytes"] = String(total) }
        return summary
    }

    private static let crashRedactions: [(String, String)] = [
        (#"(?i)\b(?:https?|wss?)://\S+"#, "<url>"), (#"(?i)\bbearer\s+\S+"#, "Bearer <redacted>"),
        (#"\btskey-[A-Za-z0-9-]+"#, "<key>"), (#"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#, "<email>"),
        (#"\b(?:\d{1,3}\.){3}\d{1,3}(?::\d+)?\b"#, "<ip>"),
        (#"(?<![A-Za-z0-9_])\[?(?:(?:[0-9A-Fa-f]{1,4}:){2,7}[0-9A-Fa-f]{0,4}|::(?:[0-9A-Fa-f]{1,4}:){0,6}[0-9A-Fa-f]{1,4})\]?(?::\d+)?"#, "<ip>"),
        (#"/(?:Users|home|private/var|var)/[^\s:]+"#, "<path>"), (#"\b0x[0-9A-Fa-f]{4,}\b"#, "<hex>"),
        (#"(?<![A-Za-z0-9_./])[A-Za-z0-9_-]{32,}(?![A-Za-z0-9_./])"#, "<token>"),
    ]

    private static func sanitizeGoCrashHeadline(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for (pattern, repl) in crashRedactions {
            if let rx = try? NSRegularExpression(pattern: pattern) {
                text = rx.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: repl)
            }
        }
        return String(String(text.unicodeScalars.filter { $0.value >= 0x20 && $0.value < 0x7F }).prefix(140)).trimmingCharacters(in: .whitespaces)
    }

    private static func sanitizeGoFrameSymbol(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespaces)
        if text.hasSuffix(")") {
            var depth = 0
            for idx in text.indices.reversed() {
                if text[idx] == ")" { depth += 1 }
                else if text[idx] == "(" { depth -= 1; if depth == 0 { text = String(text[..<idx]); break } }
            }
        }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_./*()-[]")
        return String(String(text.unicodeScalars.filter { allowed.contains($0) }).prefix(120))
    }

    private static func sanitizeGoFrameLocation(_ raw: String) -> String {
        guard let token = raw.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1).first else { return "" }
        var parts = token.split(separator: "/").map(String.init)
        if parts.count >= 2 && (parts[0] == "Users" || parts[0] == "home") { parts.removeFirst(2) }
        let tail = parts.suffix(2).joined(separator: "/")
        guard let colon = tail.lastIndex(of: ":") else { return "" }
        let file = String(tail[..<colon]), line = String(tail[tail.index(after: colon)...])
        guard !line.isEmpty, line.allSatisfy(\.isNumber) else { return "" }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_./-")
        let clean = String(file.unicodeScalars.filter { allowed.contains($0) })
        return (clean.hasSuffix(".go") || clean.hasSuffix(".s") || clean.hasSuffix(".c")) ? "\(clean):\(line)" : ""
    }

    // MARK: - Persistence Helpers

    private static func causes(_ error: Error) -> [[String: String]] {
        var out: [[String: String]] = [], cur: NSError? = error as NSError
        let domains = [NSURLErrorDomain, NSPOSIXErrorDomain, NSCocoaErrorDomain,
                       NSOSStatusErrorDomain, "kCFErrorDomainCFNetwork", "kCFErrorDomainNetwork"]
        while let item = cur, out.count < 5 {
            var row = ["domain": domains.contains(item.domain) ? item.domain : "other", "code": String(item.code)]
            for k in ["_kCFStreamErrorDomainKey", "_kCFStreamErrorCodeKey"] {
                if let v = item.userInfo[k] as? NSNumber { row[k] = v.stringValue }
            }
            out.append(row)
            cur = item.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return out
    }

    private func append(_ ring: inout [[String: Any]], _ entry: [String: Any], limit: Int) {
        ring.append(entry)
        if ring.count > limit { ring = Array(ring.suffix(limit)) }
        dirty = true
        guard !scheduled else { return }
        scheduled = true
        queue.asyncAfter(deadline: .now() + 30) { self.scheduled = false; self.write() }
    }

    private func flushLocked() {
        guard dirty || scheduled else { return }
        scheduled = false
        write()
    }

    private func restore() {
        guard needsRestore else { return }
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { needsRestore = false; return }
        catch { return }
        needsRestore = false
        guard let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            Logger(subsystem: "app.momoagent", category: "network").error("Cannot decode previous network diagnostics")
            return
        }
        routes = Array(((saved["routes"] as? [[String: Any]] ?? []) + routes).suffix(48))
        link = Array(((saved["link"] as? [[String: Any]] ?? []) + link).suffix(160))
        requests = Array(((saved["requests"] as? [[String: Any]] ?? []) + requests).suffix(96))
        chat = Array(((saved["chat"] as? [[String: Any]] ?? []) + chat).suffix(128))
    }

    private func write() {
        restore()
        guard !needsRestore else { return }
        do {
            let data = try JSONSerialization.data(withJSONObject: [
                "schema": 3, "updatedAt": Date().timeIntervalSince1970,
                "routes": routes, "requests": requests, "chat": chat, "link": link
            ], options: [.sortedKeys])
            let fm = FileManager.default
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            dirty = false
        } catch {
            Logger(subsystem: "app.momoagent", category: "network").error("Cannot save network diagnostics: \(error as NSError, privacy: .private)")
        }
    }
}

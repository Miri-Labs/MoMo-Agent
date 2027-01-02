import Foundation
import OSLog
import MoMoAgentClient

/// Bounded, local timing evidence. Never stores addresses, credentials or message content.
final class TailnetDiagnostics: @unchecked Sendable {
    static let attemptHeader = "X-MoMo-Connection-Attempt"

    private let queue = DispatchQueue(label: "app.momoagent.tailnet-diagnostics", qos: .utility)
    private let file: URL
    private var target: String?, routes: [[String: Any]] = [], requests: [[String: Any]] = [], chat: [[String: Any]] = [], link: [[String: Any]] = []
    private var latest: [String: [String: Any]] = [:], lastFailure: [String: Any]?, needsRestore = true, scheduled = false, dirty = false

    init(directory: URL) { file = directory.appendingPathComponent("network-timing.json"); queue.async { self.restore() } }
    func observePeer(_ host: String?) { queue.async { self.target = host } }

    func recordLink(_ stage: String, _ outcome: String, details: [String: String] = [:], error: Error? = nil) {
        let causes = error.map(Self.causes), at = Date().timeIntervalSince1970
        queue.async {
            var e: [String: Any] = ["stage": stage, "outcome": outcome]
            if !details.isEmpty { e["details"] = details }; e["causes"] = causes
            if var prev = self.latest[stage] { prev.removeValue(forKey: "at"); if NSDictionary(dictionary: prev).isEqual(to: e) { return } }
            e["at"] = at; self.latest[stage] = e; self.append(&self.link, e, limit: 160)
        }
    }

    func recordChat(_ operation: StaticString, state: RemoteTaskStore.ConnectionState, error: Error?, retryAt: Date?) {
        let at = Date().timeIntervalSince1970, op = operation.description, st = state.rawValue, retry = retryAt?.timeIntervalSince1970
        let (kind, code, domain, causes): (String?, Int?, String?, [[String: String]]?) = {
            guard let error else { return (nil, nil, nil, nil) }
            if case AgentClientError.http(let s, _, _, _) = error { return ("HTTP", s, nil, nil) }
            let ns = error as NSError, ok = [NSURLErrorDomain, NSPOSIXErrorDomain, NSCocoaErrorDomain, "kCFErrorDomainCFNetwork"]
            return (String(reflecting: type(of: error)), ns.code, ok.contains(ns.domain) ? ns.domain : nil, Self.causes(error))
        }()
        queue.async {
            if kind == nil, !self.needsRestore, self.chat.last?["error"] == nil { return }
            var ev: [String: Any] = ["link": self.latest]; ev["route"] = self.routes.last; ev["lastRequestFailure"] = self.lastFailure
            var e: [String: Any] = ["at": at, "operation": op, "state": st, "evidence": ev]; e["retryAt"] = retry
            if let kind { e["error"] = kind; e["code"] = code; e["causes"] = causes; e["domain"] = domain }
            if let last = self.chat.last, kind != nil, last["state"] as? String == st, last["operation"] as? String == op,
               last["error"] as? String == kind, last["code"] as? Int == code, last["domain"] as? String == domain {
                e["lastAt"] = e["at"]; e["lastEvidence"] = e["evidence"]; e["evidence"] = last["evidence"]; e["at"] = last["at"]
                e["count"] = (last["count"] as? Int ?? 1) + 1; self.chat.removeLast()
            }
            self.append(&self.chat, e, limit: 128)
        }
    }

    func recordParsedStatus(backendState: String, healthLines: [String], summary: [[String: String]], hasTarget: Bool) {
        let at = Date().timeIntervalSince1970
        queue.async {
            let ok = ["Running", "NeedsLogin", "NeedsMachineAuth", "Starting", "Stopped", "NoState", "InUseOtherUser"]
            let health = Set(healthLines.map { let t = $0.lowercased(); return t.contains("coordination server") ? "coordination-server" : (t.contains("relay") || t.contains("derp")) ? "relay" : t.contains("logged out") ? "logged-out" : "other" }).sorted()
            var obs: [String: Any] = ["backend": ok.contains(backendState) ? backendState : "unknown", "scope": hasTarget ? "pairedPeer" : "activePeers", "peers": summary, "health": health]
            if var prev = self.routes.last { prev.removeValue(forKey: "at"); if NSDictionary(dictionary: prev).isEqual(to: obs) { return } }
            obs["at"] = at; self.append(&self.routes, obs, limit: 48)
        }
    }

    func recordVideo(_ stage: String, statistics: [String: String] = [:]) {
        queue.async { self.append(&self.requests, ["at": Date().timeIntervalSince1970, "category": "desktop-video", "event": stage, "statistics": statistics], limit: 96) }
    }

    func recordAttempt(_ request: URLRequest, event: String, http: Int? = nil, lane: TailnetLane? = nil) {
        guard let cat = Self.category(request.url), let attempt = request.value(forHTTPHeaderField: Self.attemptHeader) else { return }
        let at = Date().timeIntervalSince1970
        queue.async { var e: [String: Any] = ["at": at, "category": cat, "attempt": attempt, "event": event]; e["status"] = http; e["lane"] = lane?.rawValue; self.append(&self.requests, e, limit: 96) }
    }

    func recordFailure(_ error: Error, request: URLRequest?, stage: String = "request") {
        guard let cat = Self.category(request?.url) else { return }
        let causes = Self.causes(error), code = (error as NSError).code, attempt = request?.value(forHTTPHeaderField: Self.attemptHeader)
        queue.async {
            var e: [String: Any] = ["at": Date().timeIntervalSince1970, "category": cat, "event": "failure", "stage": stage, "errorDomain": causes[0]["domain"]!, "errorCode": code, "causes": causes]
            e["attempt"] = attempt; self.lastFailure = e; self.append(&self.requests, e, limit: 96)
        }
    }

    func flushAsync() { queue.async { self.flushLocked() } }
    func flush() { queue.sync { self.flushLocked() } }

    func compactSummary() async -> [String: String] {
        await withCheckedContinuation { c in
            queue.async {
                self.restore(); var out: [String: String] = [:]
                if let last = self.routes.last {
                    let b = last["backend"] as? String ?? "unknown"
                    let p = (last["peers"] as? [[String: String]] ?? []).map { "\($0["route"] ?? "?"):\($0["online"] ?? "?")" }.joined(separator: ",")
                    out["tailnet_last_route"] = p.isEmpty ? b : "\(b)|\(p)"
                    if let h = last["health"] as? [String], !h.isEmpty { out["tailnet_health"] = h.joined(separator: ",") }
                }
                if let w = self.link.last(where: { ($0["stage"] as? String) == "wakeToFirstHeader" }),
                   let d = w["details"] as? [String: String], let ms = d["ms"] { out["tailnet_last_wake_ms"] = "\(d["category"] ?? "chat"):\(ms)ms" }
                let recent = self.link.suffix(12).compactMap { e -> String? in
                    guard let s = e["stage"] as? String, let o = e["outcome"] as? String else { return nil }
                    return (e["details"] as? [String: String])?["ms"].map { "\(s):\(o)(\($0)ms)" } ?? "\(s):\(o)"
                }
                if !recent.isEmpty { out["tailnet_recent_links"] = String(recent.joined(separator: " -> ").prefix(480)) }
                if let f = self.lastFailure { out["tailnet_last_failure"] = "\(f["category"] as? String ?? "?")/\(f["stage"] as? String ?? "?"):\(f["errorCode"] as? Int ?? 0)" }
                c.resume(returning: out)
            }
        }
    }

    static func routeSummary(_ status: [String: Any], target: String?) -> [[String: String]] {
        (status["Peer"] as? [String: [String: Any]] ?? [:]).values.compactMap { p -> [String: String]? in
            if let target { guard (p["TailscaleIPs"] as? [String] ?? []).contains(target) else { return nil } } else if p["Active"] as? Bool != true { return nil }
            let act = p["Active"] as? Bool == true, cur = p["CurAddr"] as? String ?? "", pr = p["PeerRelay"] as? String ?? "", derp = p["Relay"] as? String ?? ""
            let route = !act ? "idle" : (!cur.isEmpty ? "direct" : (!pr.isEmpty ? "peer-relay" : (!derp.isEmpty ? "derp" : "unknown")))
            var row = ["route": route, "online": p["Online"] as? Bool == true ? "yes" : "no"]
            if let m = p["InNetworkMap"] as? Bool { row["mapped"] = m ? "yes" : "no" }
            return row
        }.sorted { lhs, rhs in
            ["route", "online", "mapped"].map { lhs[$0] ?? "" }.lexicographicallyPrecedes(["route", "online", "mapped"].map { rhs[$0] ?? "" })
        }
    }

    private static let exactCategories: [String: String] = [
        "/momo/v1/conversation/messages": "messages", "/momo/v1/conversation/attachments": "conversation-attachment", "/momo/v1/conversation/works": "work-overview",
        "/momo/v1/scheduled-tasks": "scheduled-tasks", "/momo/v1/conversation/runs": "runs", "/momo/v1/conversation/read": "read",
        "/momo/v1/conversation/subscribe": "conversation-events", "/momo/v1/conversation/snapshot": "conversation-snapshot",
        "/momo/v1/conversation/feedback": "conversation-feedback", "/momo/v1/conversation/choices/respond": "choice-respond", "/momo/v1/conversation": "conversation",
        "/momo/v1/memories/learned-preferences": "learned-preferences", "/momo/v1/memories/learned-preferences/decide": "learned-preferences-decide",
        "/momo/v1/memories/learned-preferences/edit": "learned-preferences-edit", "/momo/v1/memories/learned-preferences/revoke": "learned-preferences-revoke",
        "/momo/v1/profile/preferences": "profile-preferences", "/momo/v1/space": "space", "/momo/v1/space/star": "space-star",
        "/momo/v1/space/notes": "space-notes", "/momo/v1/space/notes/delete": "space-notes-delete",
        "/momo/v1/briefing/reading": "interest-reading", "/momo/v1/briefing/editions": "today-editions", "/momo/v1/briefing/edition": "today-edition",
        "/momo/v1/model/quota": "model-quota", "/momo/v1/diagnostics/upload": "diagnostics-upload", "/v1/capabilities": "capabilities", "/pair/identity": "identity",
        "/context/v1/audio/chunks": "audio-upload", "/context/v1/audio/chunks/batch": "audio-upload-batch", "/context/v1/audio/chunks/batch-status": "audio-status",
        "/context/v1/audio/clip": "audio-clip", "/context/v1/life-illustrations/manifest": "sticker-manifest", "/context/v1/audio/stream": "audio-stream",
        "/context/v1/transcription/status": "transcription-status", "/context/v1/voiceprints/profiles": "voiceprint-profiles", "/context/v1/voiceprints/guests": "voiceprint-guests",
        "/context/v1/voiceprints/guests/claim": "voiceprint-guest-claim", "/context/v1/voiceprints/guests/dismiss": "voiceprint-guest-dismiss",
        "/context/v1/summaries": "recording-summaries", "/context/v1/summaries/lookup": "recording-summaries", "/context/v1/summaries/completed": "recording-summaries",
        "/context/v1/sources": "sources", "/context/v1/source": "source-text", "/context/v1/source/delta": "source-delta", "/context/v1/memories": "memories",
        "/context/v1/memories/graph": "memory-graph", "/context/v1/health": "health", "/context/v1/phone-sources": "phone-sources",
        "/context/v1/timeline-day-context": "timeline-day-context", "/context/v1/device-telemetry": "device-telemetry", "/context/v1/keyboard-diag": "keyboard-diag",
    ]

    static func category(_ url: URL?) -> String? {
        guard let p = url?.path else { return nil }
        if let exact = exactCategories[p] { return exact }
        if p.hasPrefix("/momo/v1/scheduled-tasks/") { return "scheduled-tasks-action" }
        if p.hasPrefix("/momo/v1/briefing/reading/image/") { return "interest-reading-image" }
        if p.hasPrefix("/momo/v1/space/thumb/") { return "space-thumb" }
        if p.hasPrefix("/momo/v1/conversation/attachments/") { return "conversation-attachment" }
        if p.hasPrefix("/momo/v1/conversation/work/") { return "work-action" }
        if p.hasPrefix("/desktop/") { let l = url?.lastPathComponent ?? ""; return ["frame", "frames", "status"].contains(l) ? "desktop-" + l : "desktop-control" }
        if p.hasPrefix("/pair/requests") { return "pairing" }
        if p.hasPrefix("/v1/runs/"), p.hasSuffix("/events") { return "events" }
        return nil
    }

    static func summarizeGoCrashLog(_ raw: String, byteCount: Int? = nil) -> [String: String]? {
        let lines = raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        guard let hi = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
        var headline = lines[hi].trimmingCharacters(in: .whitespacesAndNewlines)
        for (pat, repl) in [(#"(?i)\b(?:https?|wss?)://\S+"#, "<url>"), (#"(?i)\bbearer\s+\S+"#, "Bearer <redacted>"), (#"\btskey-[A-Za-z0-9-]+"#, "<key>"),
                            (#"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#, "<email>"), (#"\b(?:\d{1,3}\.){3}\d{1,3}(?::\d+)?\b"#, "<ip>"),
                            (#"(?<![A-Za-z0-9_])\[?(?:(?:[0-9A-Fa-f]{1,4}:){2,7}[0-9A-Fa-f]{0,4}|::(?:[0-9A-Fa-f]{1,4}:){0,6}[0-9A-Fa-f]{1,4})\]?(?::\d+)?"#, "<ip>"),
                            (#"/(?:Users|home|private/var|var)/[^\s:]+"#, "<path>"), (#"\b0x[0-9A-Fa-f]{4,}\b"#, "<hex>"), (#"(?<![A-Za-z0-9_./])[A-Za-z0-9_-]{32,}(?![A-Za-z0-9_./])"#, "<token>")] {
            if let rx = try? NSRegularExpression(pattern: pat) { headline = rx.stringByReplacingMatches(in: headline, range: NSRange(headline.startIndex..., in: headline), withTemplate: repl) }
        }
        headline = String(String(headline.unicodeScalars.filter { $0.value >= 0x20 && $0.value < 0x7F }).prefix(140)).trimmingCharacters(in: .whitespaces)
        guard !headline.isEmpty else { return nil }
        let symChars = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_./*()-[]")
        let locChars = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_./-")
        func cleanSym(_ s: String) -> String {
            var t = s.trimmingCharacters(in: .whitespaces)
            if t.hasSuffix(")") { var d = 0; for idx in t.indices.reversed() { d += t[idx] == ")" ? 1 : (t[idx] == "(" ? -1 : 0); if d == 0 { t = String(t[..<idx]); break } } }
            return String(String(t.unicodeScalars.filter { symChars.contains($0) }).prefix(120))
        }
        func cleanLoc(_ s: String) -> String {
            guard let tok = s.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1).first else { return "" }
            var parts = tok.split(separator: "/").map(String.init)
            if parts.count >= 2 && (parts[0] == "Users" || parts[0] == "home") { parts.removeFirst(2) }
            let tail = parts.suffix(2).joined(separator: "/")
            guard let c = tail.lastIndex(of: ":") else { return "" }
            let file = String(String(tail[..<c]).unicodeScalars.filter { locChars.contains($0) }), line = String(tail[tail.index(after: c)...])
            return (!line.isEmpty && line.allSatisfy(\.isNumber) && (file.hasSuffix(".go") || file.hasSuffix(".s") || file.hasSuffix(".c"))) ? "\(file):\(line)" : ""
        }
        var frames: [String] = [], createdBy: String?, inG = false, i = hi + 1
        while i < lines.count {
            let line = lines[i], t = line.trimmingCharacters(in: .whitespaces)
            if !inG { inG = t.hasPrefix("goroutine "); i += 1; continue }
            if t.isEmpty { break }
            let loc = (i + 1 < lines.count && (lines[i + 1].hasPrefix("\t") || lines[i + 1].hasPrefix(" "))) ? cleanLoc(lines[i + 1]) : ""
            if t.hasPrefix("created by ") {
                let sym = cleanSym(String(t.dropFirst(11)).components(separatedBy: " in goroutine ").first ?? "")
                if !sym.isEmpty { createdBy = loc.isEmpty ? sym : "\(sym)@\(loc)" }; break
            }
            if !line.hasPrefix("\t") && !line.hasPrefix(" ") && frames.count < 6 {
                let sym = cleanSym(t); if !sym.isEmpty { frames.append(loc.isEmpty ? sym : "\(sym)@\(loc)") }; if !loc.isEmpty { i += 1 }
            }
            i += 1
        }
        var summary = ["headline": headline]
        if !frames.isEmpty { summary["topFrames"] = String(frames.joined(separator: " <- ").prefix(512)) }
        if let createdBy { summary["createdBy"] = String(createdBy.prefix(160)) }
        if let b = byteCount ?? Optional(raw.utf8.count), b > 0 { summary["bytes"] = String(b) }
        return summary
    }

    private static func causes(_ error: Error) -> [[String: String]] {
        var out: [[String: String]] = [], cur: NSError? = error as NSError
        let domains = [NSURLErrorDomain, NSPOSIXErrorDomain, NSCocoaErrorDomain, NSOSStatusErrorDomain, "kCFErrorDomainCFNetwork", "kCFErrorDomainNetwork"]
        while let item = cur, out.count < 5 {
            var row = ["domain": domains.contains(item.domain) ? item.domain : "other", "code": String(item.code)]
            for k in ["_kCFStreamErrorDomainKey", "_kCFStreamErrorCodeKey"] { if let v = item.userInfo[k] as? NSNumber { row[k] = v.stringValue } }
            out.append(row); cur = item.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return out
    }

    private func append(_ ring: inout [[String: Any]], _ entry: [String: Any], limit: Int) {
        ring.append(entry); if ring.count > limit { ring = Array(ring.suffix(limit)) }; dirty = true
        guard !scheduled else { return }; scheduled = true
        queue.asyncAfter(deadline: .now() + 30) { self.scheduled = false; self.write() }
    }

    private func flushLocked() { guard dirty || scheduled else { return }; scheduled = false; write() }

    private func restore() {
        guard needsRestore else { return }
        let data: Data
        do { data = try Data(contentsOf: file) } catch CocoaError.fileReadNoSuchFile { needsRestore = false; return } catch { return }
        needsRestore = false
        guard let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        routes = Array(((saved["routes"] as? [[String: Any]] ?? []) + routes).suffix(48))
        link = Array(((saved["link"] as? [[String: Any]] ?? []) + link).suffix(160))
        requests = Array(((saved["requests"] as? [[String: Any]] ?? []) + requests).suffix(96))
        chat = Array(((saved["chat"] as? [[String: Any]] ?? []) + chat).suffix(128))
    }

    private func write() {
        restore(); guard !needsRestore else { return }
        do {
            let data = try JSONSerialization.data(withJSONObject: ["schema": 3, "updatedAt": Date().timeIntervalSince1970, "routes": routes, "requests": requests, "chat": chat, "link": link], options: [.sortedKeys])
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            dirty = false
        } catch { Logger(subsystem: "app.momoagent", category: "network").error("Cannot save network diagnostics: \(error as NSError, privacy: .private)") }
    }
}

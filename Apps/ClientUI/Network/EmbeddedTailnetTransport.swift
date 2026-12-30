import Foundation
import MoMoAgentClient

enum TailnetLane: String, CaseIterable {
    case interactive, attachments, events, playback, stickers, bulk, context
    case desktopControl = "desktop-control"
    case desktopMedia = "desktop-media"

    init(request: URLRequest, url: URL) {
        let p = url.path, bodyLen = request.httpBody?.count ?? 0
        if p.hasPrefix("/desktop/") { self = ["frame", "frames"].contains(url.lastPathComponent) ? .desktopMedia : .desktopControl }
        else if p == "/momo/v1/conversation/subscribe" || (p.hasPrefix("/v1/runs/") && p.hasSuffix("/events")) { self = .events }
        else if p == "/momo/v1/conversation/attachments" || p.hasPrefix("/momo/v1/conversation/attachments/") || (p == "/momo/v1/conversation/messages" && bodyLen > 32 * 1024) { self = .attachments }
        else if p.hasPrefix("/context/v1/life-illustrations/") || p.hasPrefix("/momo/v1/briefing/reading/image/") || request.value(forHTTPHeaderField: "X-MoMo-Prefetch") == "1" { self = .stickers }
        else if p == "/context/v1/audio/clip" || p == "/context/v1/audio/stream" || (p.hasPrefix("/context/v1/voiceprints/profiles/") && p.hasSuffix("/audio")) { self = .playback }
        else if p == "/context/v1/audio/chunks" || p.hasPrefix("/context/v1/audio/chunks/") || p == "/context/v1/speech/dictate"
                || (p.hasPrefix("/context/v1/voiceprints/profiles/") && p.contains("/samples"))
                || (request.networkServiceType != .responsiveData && bodyLen > 64 * 1024) { self = .bulk }
        else if p.hasPrefix("/context/v1/voiceprints/") || p == "/context/v1/transcription/status" || p == "/context/v1/transcription/retranscribe" || p == "/context/v1/speech/settings" { self = .interactive }
        else if p.hasPrefix("/context/") { self = .context }
        else { self = .interactive }
    }
}

struct EmbeddedTailnetTransport: AgentTransport {
    let network: EmbeddedTailnet, endpoint: URL, requiresExclusiveRouting = true

    func open(_ request: URLRequest) async throws -> AgentByteStream? {
        guard TailnetEndpoint.isOrigin(endpoint), let url = request.url, TailnetEndpoint.accepts(url),
              url.host == endpoint.host, url.port == endpoint.port else { throw TailnetError.invalidEndpoint }
        let lane = TailnetLane(request: request, url: url), gate = network.priorityGate
        let deferrable = TransportPriorityGate.isDeferrableBackgroundRequest(request)
        if deferrable { try await gate.waitForBackgroundSlot() }
        let critical = !deferrable && TransportPriorityGate.isCriticalChatRequest(request)
        if critical { await gate.beginCriticalRequest() }
        do {
            var attempt = 0
            while true {
                let started = ContinuousClock.now
                do {
                    var tagged = request
                    if lane != .desktopControl && lane != .desktopMedia && TailnetDiagnostics.category(url) != nil {
                        tagged.setValue(UUID().uuidString, forHTTPHeaderField: TailnetDiagnostics.attemptHeader)
                        network.diagnostics.recordAttempt(tagged, event: "start", lane: lane)
                    }
                    let stream = try await network.openDirectByteStream(tagged, lane: lane)
                    if critical { await gate.endCriticalRequest() }
                    return stream
                } catch {
                    guard attempt == 0, Self.canRetryBeforeResponse(request, after: error, elapsed: started.duration(to: .now)) else { throw error }
                    attempt += 1; try await Task.sleep(for: .milliseconds(200))
                }
            }
        } catch {
            if critical { await gate.endCriticalRequest() }
            throw error
        }
    }

    static func canRetryBeforeResponse(_ request: URLRequest, after error: Error, elapsed: Duration = .zero) -> Bool {
        guard !AgentTransportFailure.isCancelled(error), !(error is AgentClientError), request.httpBodyStream == nil else { return false }
        let m = (request.httpMethod ?? "GET").uppercased()
        guard ["GET", "HEAD"].contains(m) || request.value(forHTTPHeaderField: "Idempotency-Key") != nil else { return false }
        let isLargeBody = (request.httpBody?.count ?? 0) > 32 * 1024
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            let code = URLError.Code(rawValue: ns.code)
            if isLargeBody, code != .badURL { return false }
            if code == .timedOut, elapsed >= .seconds(2) { return false }
            return [.badURL, .timedOut, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet].contains(code)
        }
        return !isLargeBody && AgentTransportFailure.isSocketOrLinkFailure(error)
    }
}

import Foundation
import MoMoAgentClient

enum TailnetLane: String, CaseIterable {
    case interactive, attachments, events, playback, stickers, bulk, context
    case desktopControl = "desktop-control"
    case desktopMedia = "desktop-media"

    init(request: URLRequest, url: URL) {
        let path = url.path
        if path.hasPrefix("/desktop/") {
            self = ["frame", "frames"].contains(url.lastPathComponent) ? .desktopMedia : .desktopControl
        } else if path == "/momo/v1/conversation/subscribe" || (path.hasPrefix("/v1/runs/") && path.hasSuffix("/events")) {
            self = .events
        } else if path == "/momo/v1/conversation/attachments"
                    || path.hasPrefix("/momo/v1/conversation/attachments/")
                    || (path == "/momo/v1/conversation/messages" && (request.httpBody?.count ?? 0) > 32 * 1024) {
            // Isolate large photo/file chat uploads and binary attachment downloads onto their own h2c lane
            // so they neither head-of-line block lightweight interactive RPCs/probes nor get killed when
            // `.interactive` probes reset or stall behind multi-MB `.bulk` audio chunk uploads over DERP.
            self = .attachments
        } else if path.hasPrefix("/context/v1/life-illustrations/")
                    || path.hasPrefix("/momo/v1/briefing/reading/image/")
                    || request.value(forHTTPHeaderField: "X-MoMo-Prefetch") == "1" {
            self = .stickers
        } else if path == "/context/v1/audio/clip" || path == "/context/v1/audio/stream"
                    || (path.hasPrefix("/context/v1/voiceprints/profiles/") && path.hasSuffix("/audio")) {
            self = .playback
        } else if path == "/context/v1/audio/chunks" || path.hasPrefix("/context/v1/audio/chunks/")
                    || path == "/context/v1/speech/dictate"
                    || (path.hasPrefix("/context/v1/voiceprints/profiles/") && path.contains("/samples"))
                    || (request.networkServiceType != .responsiveData && (request.httpBody?.count ?? 0) > 64 * 1024) {
            self = .bulk
        } else if path.hasPrefix("/context/v1/voiceprints/")
                    || path == "/context/v1/transcription/status"
                    || path == "/context/v1/transcription/retranscribe"
                    || path == "/context/v1/speech/settings" {
            // Isolate lightweight user-interactive speaker labeling and speech controls from
            // multi-MB background transcript/memory syncs on `.context`.
            self = .interactive
        } else if path.hasPrefix("/context/") {
            self = .context
        } else {
            self = .interactive
        }
    }
}

struct EmbeddedTailnetTransport: AgentTransport {
    let network: EmbeddedTailnet
    let endpoint: URL
    let requiresExclusiveRouting = true

    func open(_ request: URLRequest) async throws -> AgentByteStream? {
        guard TailnetEndpoint.isOrigin(endpoint), let url = request.url, TailnetEndpoint.accepts(url),
              url.host == endpoint.host, url.port == endpoint.port else { throw TailnetError.invalidEndpoint }
        let lane = TailnetLane(request: request, url: url)
        let gate = network.priorityGate
        let deferrable = TransportPriorityGate.isDeferrableBackgroundRequest(request)
        if deferrable {
            try await gate.waitForBackgroundSlot()
        }
        let critical = !deferrable && TransportPriorityGate.isCriticalChatRequest(request)
        if critical {
            await gate.beginCriticalRequest()
        }
        do {
            let stream = try await openWithSingleRetry(request, url: url, lane: lane)
            if critical { await gate.endCriticalRequest() }
            return stream
        } catch {
            if critical { await gate.endCriticalRequest() }
            throw error
        }
    }

    private func openWithSingleRetry(_ request: URLRequest, url: URL, lane: TailnetLane) async throws -> AgentByteStream {
        var attempt = 0
        while true {
            let attemptStarted = ContinuousClock.now
            do {
                return try await openOnce(request, url: url, lane: lane)
            } catch {
                let elapsed = attemptStarted.duration(to: .now)
                guard attempt == 0,
                      Self.canRetryBeforeResponse(request, after: error, elapsed: elapsed) else {
                    throw error
                }
                attempt += 1
                try await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    private func openOnce(_ request: URLRequest, url: URL, lane: TailnetLane) async throws -> AgentByteStream {
        let desktop = lane == .desktopControl || lane == .desktopMedia
        var tagged = request
        if !desktop, TailnetDiagnostics.category(url) != nil {
            tagged.setValue(UUID().uuidString, forHTTPHeaderField: TailnetDiagnostics.attemptHeader)
            network.diagnostics.recordAttempt(tagged, event: "start", lane: lane)
        }
        return try await network.openDirectByteStream(tagged, lane: lane)
    }

    static func canRetryBeforeResponse(_ request: URLRequest, after error: Error, elapsed: Duration = .zero) -> Bool {
        guard !AgentTransportFailure.isCancelled(error), !(error is AgentClientError), request.httpBodyStream == nil else { return false }
        let method = (request.httpMethod ?? "GET").uppercased()
        let idempotent = ["GET", "HEAD"].contains(method) || request.value(forHTTPHeaderField: "Idempotency-Key") != nil
        guard idempotent else { return false }
        let isLargeBody = (request.httpBody?.count ?? 0) > 32 * 1024
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            let code = URLError.Code(rawValue: nsError.code)
            if isLargeBody, code != .badURL {
                // Large (>32 KB) uploads may already have transmitted bytes before failing;
                // never duplicate a multi-MB body in a hidden 200ms transport retry.
                return false
            }
            if code == .timedOut, elapsed >= .seconds(2) {
                return false
            }
            return [.badURL, .timedOut, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet].contains(code)
        }
        if isLargeBody { return false }
        return AgentTransportFailure.isSocketOrLinkFailure(error)
    }
}

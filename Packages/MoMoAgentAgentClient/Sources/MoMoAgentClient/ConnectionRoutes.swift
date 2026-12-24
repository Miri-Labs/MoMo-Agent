import Foundation

/// Ordered transport route class modeled after T3 Code's `routes.ts`.
/// Lower raw value = preferred (faster, lower latency, more direct).
public enum ConnectionRouteKind: Int, Codable, Comparable, Sendable, CaseIterable {
    case loopback = 0
    case lan = 1
    case tailnet = 2
    case directHTTPS = 3
    case relay = 4

    public static func < (lhs: ConnectionRouteKind, rhs: ConnectionRouteKind) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Loopback and LAN hosts answer within a couple seconds or are unreachable.
    public var isNearby: Bool {
        self == .loopback || self == .lan
    }

    public var displayName: String {
        switch self {
        case .loopback: return String(localized: "本机回环")
        case .lan: return String(localized: "局域网直连")
        case .tailnet: return String(localized: "Tailscale 专网")
        case .directHTTPS: return String(localized: "HTTPS 直连")
        case .relay: return String(localized: "加密中继")
        }
    }

    public static func classify(baseURL: URL, network: String?) -> ConnectionRouteKind {
        if network == "relay" { return .relay }
        let host = (baseURL.host ?? "").lowercased()
        if host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]" {
            return .loopback
        }
        if network == "tailscale" || TailnetEndpoint.isAddress(host) || host.hasSuffix(".ts.net") {
            return .tailnet
        }
        if isPrivateLANHost(host) {
            return .lan
        }
        return .directHTTPS
    }

    public static func isPrivateLANHost(_ host: String) -> Bool {
        if host.hasSuffix(".local") { return true }
        let parts = host.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4 else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        return false
    }
}

/// One candidate route to reach the same paired Mac execution identity.
public struct ConnectionRoute: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let baseURL: URL
    public let dataURL: URL?
    public let network: String?
    public let relayCode: String?

    public var kind: ConnectionRouteKind {
        ConnectionRouteKind.classify(baseURL: baseURL, network: network)
    }

    /// Whether credentials may be sent directly without a pre-flight public identity check.
    /// HTTPS proves peer identity via TLS; loopback cannot roam; Tailnet/Relay use authenticated tunnels.
    /// Plain HTTP on a LAN IP could belong to another machine on a different Wi-Fi network.
    public var keepsItsHost: Bool {
        if baseURL.scheme?.lowercased() == "https" { return true }
        switch kind {
        case .loopback, .tailnet, .relay: return true
        case .lan, .directHTTPS: return false
        }
    }

    public init(
        id: String? = nil,
        baseURL: URL,
        dataURL: URL? = nil,
        network: String? = nil,
        relayCode: String? = nil
    ) {
        self.baseURL = baseURL
        self.dataURL = dataURL
        self.network = network
        self.relayCode = relayCode
        self.id = id ?? Self.canonicalID(baseURL: baseURL, network: network)
    }

    public static func canonicalID(baseURL: URL, network: String?) -> String {
        let kind = ConnectionRouteKind.classify(baseURL: baseURL, network: network)
        let host = (baseURL.host ?? "").lowercased()
        let port = baseURL.port.map { ":\($0)" } ?? ""
        return "\(kind.rawValue):\(baseURL.scheme?.lowercased() ?? "http")://\(host)\(port)"
    }
}

/// Endpoint advertisement reported by the Mac server over an authenticated connection.
public struct ReportedDirectEndpoint: Codable, Sendable, Equatable {
    public let baseURL: URL
    public let dataURL: URL?
    public let network: String?
    public let relayCode: String?

    enum CodingKeys: String, CodingKey {
        case baseURL = "base_url"
        case dataURL = "data_url"
        case network
        case relayCode = "relay_code"
    }

    public init(baseURL: URL, dataURL: URL? = nil, network: String? = nil, relayCode: String? = nil) {
        self.baseURL = baseURL
        self.dataURL = dataURL
        self.network = network
        self.relayCode = relayCode
    }
}

/// Manages ordered routes, learned endpoints, silent-route exponential backoff, and
/// better-route cooldowns so flaky higher-priority routes cannot cause route flapping.
public struct ConnectionRouteCatalog: Sendable {
    public struct SilentRouteState: Sendable, Equatable {
        public let failures: Int
        public let backoffUntil: ContinuousClock.Instant
    }

    public static let betterRouteCheckInterval: Duration = .seconds(60)
    public static let silentRouteBackoffMax: Duration = .seconds(1_800)
    public static let betterRouteCooldown: Duration = .seconds(300)

    public private(set) var routes: [ConnectionRoute]
    private var silentRoutes: [String: SilentRouteState] = [:]
    private var cooldowns: [String: ContinuousClock.Instant] = [:]

    public init(primary: ConnectionRoute, alternates: [ConnectionRoute] = []) {
        self.routes = []
        insert(primary, aheadOfSameKind: true)
        for route in alternates {
            insert(route, aheadOfSameKind: false)
        }
    }

    public mutating func insert(_ route: ConnectionRoute, aheadOfSameKind: Bool = false) {
        if let existingIdx = routes.firstIndex(where: { $0.id == route.id }) {
            routes[existingIdx] = route
            return
        }
        let targetKind = route.kind
        let insertIdx = routes.firstIndex { existing in
            existing.kind > targetKind || (aheadOfSameKind && existing.kind == targetKind)
        }
        if let insertIdx {
            routes.insert(route, at: insertIdx)
        } else {
            routes.append(route)
        }
    }

    /// Merges server-advertised routes safely. Only accepts encrypted or loopback endpoints
    /// (`keepsItsHost == true`) and authenticated HTTPS E2EE relays with a valid 43-char relay code.
    /// When `reconcile` is `true`, performs safe per-category reconciliation:
    /// - Prunes non-primary `.relay` routes when `backupRelayEnabled == false`, or replaces stale
    ///   non-primary `.relay` routes when a replacement relay is reported.
    /// - Replaces stale non-primary `.tailnet` routes ONLY when a newer `.tailnet` route is reported,
    ///   never deleting a valid Tailscale route just because Mac's Tailscale was transiently `starting`.
    @discardableResult
    public mutating func learn(
        _ reported: [ReportedDirectEndpoint],
        reconcile: Bool = false,
        backupRelayEnabled: Bool? = nil,
        preserving primaryID: String? = nil
    ) -> Bool {
        let previous = routes
        var validIDs = Set<String>()
        var reportedKinds = Set<ConnectionRouteKind>()
        for item in reported {
            if item.network == "relay" {
                guard item.baseURL.scheme?.lowercased() == "https",
                      let code = item.relayCode,
                      code.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil,
                      Data(relayBase64URL: code)?.count == 32 else {
                    continue
                }
            }
            let route = ConnectionRoute(
                baseURL: item.baseURL,
                dataURL: item.dataURL,
                network: item.network,
                relayCode: item.relayCode
            )
            guard route.keepsItsHost else { continue }
            validIDs.insert(route.id)
            reportedKinds.insert(route.kind)
            insert(route, aheadOfSameKind: false)
        }
        if reconcile {
            let removedIDs = Set(routes.compactMap { route -> String? in
                guard route.id != primaryID, !validIDs.contains(route.id) else { return nil }
                if route.kind == .relay {
                    // Prune stale/disabled backup relay when server explicitly reports backup disabled
                    // OR reports a newer relay replacement.
                    if backupRelayEnabled == false || reportedKinds.contains(.relay) {
                        return route.id
                    }
                    return nil
                }
                if route.kind == .tailnet {
                    // Replace stale Tailscale IP only when server advertises a newer Tailscale IP;
                    // never delete Tailscale while Mac is transiently starting/reconnecting.
                    return reportedKinds.contains(.tailnet) ? route.id : nil
                }
                if reportedKinds.contains(route.kind) {
                    return route.id
                }
                return nil
            })
            if !removedIDs.isEmpty {
                routes.removeAll { removedIDs.contains($0.id) }
                for id in removedIDs {
                    silentRoutes.removeValue(forKey: id)
                    cooldowns.removeValue(forKey: id)
                }
            }
        }
        return routes != previous
    }

    /// Promotes `newPrimary` while preserving silent-route backoffs and better-route cooldowns
    /// for all other routes so switching away from a flaky route cannot cause route flapping.
    public func promoting(_ newPrimary: ConnectionRoute) -> ConnectionRouteCatalog {
        var copy = self
        copy.insert(newPrimary, aheadOfSameKind: true)
        copy.silentRoutes.removeValue(forKey: newPrimary.id)
        copy.cooldowns.removeValue(forKey: newPrimary.id)
        return copy
    }

    /// Clears silent-route backoff after a network path switch so previously unreachable
    /// routes (e.g. home LAN / Tailscale) are immediately re-evaluated.
    public mutating func resetSilentBackoff() {
        silentRoutes.removeAll()
    }

    public mutating func markRouteSilent(_ routeID: String, now: ContinuousClock.Instant = .now) {
        let failures = (silentRoutes[routeID]?.failures ?? 0) + 1
        let shift = min(failures, 5)
        let rawSeconds = min(1_800, 60 * (1 << shift))
        silentRoutes[routeID] = SilentRouteState(
            failures: failures,
            backoffUntil: now.advanced(by: .seconds(rawSeconds))
        )
    }

    public mutating func markRouteResponsive(_ routeID: String) {
        silentRoutes.removeValue(forKey: routeID)
    }

    /// Applies a 5-minute cooldown when a better route passed preflight but failed to connect.
    public mutating func markBetterRouteFailed(_ routeID: String, now: ContinuousClock.Instant = .now) {
        cooldowns[routeID] = now.advanced(by: Self.betterRouteCooldown)
    }

    /// Returns alternate routes eligible for active failover, respecting silent-route backoff
    /// unless `includeSilent` is true (e.g. explicit user manual retry).
    public func eligibleFailoverRoutes(
        excluding activeRouteID: String,
        includeSilent: Bool = false,
        now: ContinuousClock.Instant = .now
    ) -> [ConnectionRoute] {
        routes.filter { route in
            guard route.id != activeRouteID, route.keepsItsHost || route.network == "relay" else { return false }
            if !includeSilent, let silent = silentRoutes[route.id], silent.backoffUntil > now {
                return false
            }
            return true
        }
    }

    /// Returns routes strictly higher priority than `activeRouteID` that are eligible for preflight now.
    public func eligibleBetterRoutes(
        than activeRouteID: String,
        now: ContinuousClock.Instant = .now
    ) -> [ConnectionRoute] {
        guard let activeIndex = routes.firstIndex(where: { $0.id == activeRouteID }), activeIndex > 0 else {
            return []
        }
        return routes[0..<activeIndex].filter { route in
            if let until = cooldowns[route.id], until > now { return false }
            if let silent = silentRoutes[route.id], silent.backoffUntil > now { return false }
            return true
        }
    }
}

/// T3 Code-style parallel route racer:
/// Fires reachability checks for all routes simultaneously, gives higher-priority direct routes
/// a bounded `headStart` (default 500ms), and immediately selects the highest-priority answering
/// route without waiting out dead routes' full timeout.
public enum ConnectionRouteRacer {
    public enum CheckOutcome: Sendable, Equatable {
        case answered
        case silent
    }

    public static func selectRoute(
        from routes: [ConnectionRoute],
        headStart: Duration = .milliseconds(500),
        check: @escaping @Sendable (ConnectionRoute) async -> CheckOutcome
    ) async -> ConnectionRoute? {
        guard !routes.isEmpty else { return nil }
        if routes.count == 1 { return routes[0] }

        enum Event: Sendable {
            case result(Int, CheckOutcome)
            case headStartExpired
        }

        let (stream, continuation) = AsyncStream<Event>.makeStream()
        let tasks: [Task<Void, Never>] = routes.enumerated().map { idx, route in
            Task {
                let outcome = await check(route)
                continuation.yield(.result(idx, outcome))
            }
        }
        let timerTask = Task<Void, Never> {
            do { try await Task.sleep(for: headStart) } catch { return }
            continuation.yield(.headStartExpired)
        }
        defer {
            timerTask.cancel()
            for t in tasks { t.cancel() }
            continuation.finish()
        }

        var outcomes = [CheckOutcome?](repeating: nil, count: routes.count)
        var headStartElapsed = false
        var finishedCount = 0

        for await event in stream {
            switch event {
            case .headStartExpired:
                headStartElapsed = true
            case .result(let idx, let outcome):
                if outcomes[idx] == nil { finishedCount += 1 }
                outcomes[idx] = outcome
            }

            // Pick the highest-priority route that answered if every higher-priority route has
            // either already reported `.silent` OR the shared `headStart` window has expired.
            if let winnerIdx = bestWinner(outcomes: outcomes, headStartElapsed: headStartElapsed) {
                return routes[winnerIdx]
            }
            if finishedCount == routes.count {
                return routes.first
            }
        }
        return routes.first
    }

    private static func bestWinner(outcomes: [CheckOutcome?], headStartElapsed: Bool) -> Int? {
        for idx in outcomes.indices {
            switch outcomes[idx] {
            case .answered:
                return idx
            case .silent:
                continue
            case nil:
                // A higher-priority route is still in flight; wait for it only while headStart lasts.
                if !headStartElapsed { return nil }
            }
        }
        return nil
    }
}

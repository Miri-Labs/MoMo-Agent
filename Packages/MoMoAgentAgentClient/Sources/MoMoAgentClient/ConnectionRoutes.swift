import Foundation

/// Ordered transport route class (lower rawValue = faster, more direct).
public enum ConnectionRouteKind: Int, Codable, Comparable, Sendable, CaseIterable {
    case loopback = 0, lan = 1, tailnet = 2, directHTTPS = 3, relay = 4

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    public var isNearby: Bool { self == .loopback || self == .lan }

    public var displayName: String {
        switch self {
        case .loopback: String(localized: "本机回环")
        case .lan: String(localized: "局域网直连")
        case .tailnet: String(localized: "Tailscale 专网")
        case .directHTTPS: String(localized: "HTTPS 直连")
        case .relay: String(localized: "加密中继")
        }
    }

    public static func classify(baseURL: URL, network: String?) -> Self {
        if network == "relay" { return .relay }
        let host = (baseURL.host ?? "").lowercased()
        if ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) { return .loopback }
        if network == "tailscale" || TailnetEndpoint.isAddress(host) || host.hasSuffix(".ts.net") { return .tailnet }
        return isPrivateLANHost(host) ? .lan : .directHTTPS
    }

    public static func isPrivateLANHost(_ host: String) -> Bool {
        if host.hasSuffix(".local") { return true }
        let p = host.split(separator: ".").compactMap { UInt8($0) }
        return p.count == 4 && (p[0] == 10 || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 192 && p[1] == 168))
    }
}

public struct ConnectionRoute: Codable, Sendable, Equatable, Identifiable {
    public let id: String, baseURL: URL, dataURL: URL?, network: String?, relayCode: String?

    public var kind: ConnectionRouteKind { ConnectionRouteKind.classify(baseURL: baseURL, network: network) }
    public var keepsItsHost: Bool {
        baseURL.scheme?.lowercased() == "https" || kind == .loopback || kind == .tailnet || kind == .relay
    }

    public init(id: String? = nil, baseURL: URL, dataURL: URL? = nil, network: String? = nil, relayCode: String? = nil) {
        self.baseURL = baseURL; self.dataURL = dataURL; self.network = network; self.relayCode = relayCode
        self.id = id ?? Self.canonicalID(baseURL: baseURL, network: network)
    }

    public static func canonicalID(baseURL: URL, network: String?) -> String {
        let kind = ConnectionRouteKind.classify(baseURL: baseURL, network: network)
        let host = (baseURL.host ?? "").lowercased(), port = baseURL.port.map { ":\($0)" } ?? ""
        return "\(kind.rawValue):\(baseURL.scheme?.lowercased() ?? "http")://\(host)\(port)"
    }
}

public struct ReportedDirectEndpoint: Codable, Sendable, Equatable {
    public let baseURL: URL, dataURL: URL?, network: String?, relayCode: String?
    enum CodingKeys: String, CodingKey { case baseURL = "base_url", dataURL = "data_url", network, relayCode = "relay_code" }

    public init(baseURL: URL, dataURL: URL? = nil, network: String? = nil, relayCode: String? = nil) {
        self.baseURL = baseURL; self.dataURL = dataURL; self.network = network; self.relayCode = relayCode
    }
}

/// Manages ordered routes, learned endpoints, silent-route exponential backoff, and better-route cooldowns.
public struct ConnectionRouteCatalog: Sendable {
    public struct SilentRouteState: Sendable, Equatable { public let failures: Int, backoffUntil: ContinuousClock.Instant }

    public static let betterRouteCheckInterval: Duration = .seconds(60)
    public static let silentRouteBackoffMax: Duration = .seconds(1_800)
    public static let betterRouteCooldown: Duration = .seconds(300)

    public private(set) var routes: [ConnectionRoute] = []
    private var silentRoutes: [String: SilentRouteState] = [:]
    private var cooldowns: [String: ContinuousClock.Instant] = [:]

    public init(primary: ConnectionRoute, alternates: [ConnectionRoute] = []) {
        insert(primary, aheadOfSameKind: true)
        alternates.forEach { insert($0, aheadOfSameKind: false) }
    }

    public mutating func insert(_ route: ConnectionRoute, aheadOfSameKind: Bool = false) {
        if let idx = routes.firstIndex(where: { $0.id == route.id }) { routes[idx] = route; return }
        if let idx = routes.firstIndex(where: { $0.kind > route.kind || (aheadOfSameKind && $0.kind == route.kind) }) {
            routes.insert(route, at: idx)
        } else {
            routes.append(route)
        }
    }

    @discardableResult
    public mutating func learn(_ reported: [ReportedDirectEndpoint], reconcile: Bool = false,
                               backupRelayEnabled: Bool? = nil, preserving primaryID: String? = nil) -> Bool {
        let previous = routes
        var validIDs = Set<String>(), reportedKinds = Set<ConnectionRouteKind>()
        for item in reported {
            if item.network == "relay" {
                guard item.baseURL.scheme?.lowercased() == "https", let code = item.relayCode,
                      code.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil,
                      Data(relayBase64URL: code)?.count == 32 else { continue }
            }
            let route = ConnectionRoute(baseURL: item.baseURL, dataURL: item.dataURL, network: item.network, relayCode: item.relayCode)
            guard route.keepsItsHost else { continue }
            validIDs.insert(route.id); reportedKinds.insert(route.kind); insert(route, aheadOfSameKind: false)
        }
        if reconcile {
            let removed = Set(routes.compactMap { route -> String? in
                guard route.id != primaryID, !validIDs.contains(route.id) else { return nil }
                if route.kind == .relay { return (backupRelayEnabled == false || reportedKinds.contains(.relay)) ? route.id : nil }
                return reportedKinds.contains(route.kind) ? route.id : nil
            })
            if !removed.isEmpty {
                routes.removeAll { removed.contains($0.id) }
                removed.forEach { silentRoutes.removeValue(forKey: $0); cooldowns.removeValue(forKey: $0) }
            }
        }
        return routes != previous
    }

    public func promoting(_ newPrimary: ConnectionRoute) -> Self {
        var copy = self
        copy.insert(newPrimary, aheadOfSameKind: true)
        copy.silentRoutes.removeValue(forKey: newPrimary.id)
        copy.cooldowns.removeValue(forKey: newPrimary.id)
        return copy
    }

    public mutating func resetSilentBackoff() { silentRoutes.removeAll() }
    public mutating func markRouteResponsive(_ routeID: String) { silentRoutes.removeValue(forKey: routeID) }
    public mutating func markBetterRouteFailed(_ routeID: String, now: ContinuousClock.Instant = .now) {
        cooldowns[routeID] = now.advanced(by: Self.betterRouteCooldown)
    }

    public mutating func markRouteSilent(_ routeID: String, now: ContinuousClock.Instant = .now) {
        let n = (silentRoutes[routeID]?.failures ?? 0) + 1
        silentRoutes[routeID] = SilentRouteState(failures: n, backoffUntil: now.advanced(by: .seconds(min(1_800, 60 * (1 << min(n, 5))))))
    }

    public func eligibleFailoverRoutes(excluding activeRouteID: String, includeSilent: Bool = false,
                                       now: ContinuousClock.Instant = .now) -> [ConnectionRoute] {
        routes.filter { route in
            route.id != activeRouteID && (route.keepsItsHost || route.network == "relay")
                && (includeSilent || !(silentRoutes[route.id].map { $0.backoffUntil > now } ?? false))
        }
    }

    public func eligibleBetterRoutes(than activeRouteID: String, now: ContinuousClock.Instant = .now) -> [ConnectionRoute] {
        guard let idx = routes.firstIndex(where: { $0.id == activeRouteID }), idx > 0 else { return [] }
        return routes[0..<idx].filter { r in
            !(cooldowns[r.id].map { $0 > now } ?? false) && !(silentRoutes[r.id].map { $0.backoffUntil > now } ?? false)
        }
    }
}

/// Parallel route racer with a bounded head-start for higher-priority direct routes.
public enum ConnectionRouteRacer {
    public enum CheckOutcome: Sendable, Equatable { case answered, silent }

    public static func selectRoute(from routes: [ConnectionRoute], headStart: Duration = .milliseconds(500),
                                   check: @escaping @Sendable (ConnectionRoute) async -> CheckOutcome) async -> ConnectionRoute? {
        guard routes.count > 1 else { return routes.first }
        enum Event: Sendable { case result(Int, CheckOutcome), headStartExpired }
        let (stream, cont) = AsyncStream<Event>.makeStream()
        let tasks = routes.enumerated().map { idx, route in Task { cont.yield(.result(idx, await check(route))) } }
        let timer = Task { if (try? await Task.sleep(for: headStart)) != nil { cont.yield(.headStartExpired) } }
        defer { timer.cancel(); tasks.forEach { $0.cancel() }; cont.finish() }

        var outcomes = [CheckOutcome?](repeating: nil, count: routes.count), expired = false, done = 0
        for await ev in stream {
            switch ev {
            case .headStartExpired: expired = true
            case .result(let idx, let out): if outcomes[idx] == nil { done += 1 }; outcomes[idx] = out
            }
            if let winner = bestWinner(outcomes: outcomes, headStartElapsed: expired) { return routes[winner] }
            if done == routes.count { return routes.first }
        }
        return routes.first
    }

    private static func bestWinner(outcomes: [CheckOutcome?], headStartElapsed: Bool) -> Int? {
        for idx in outcomes.indices {
            switch outcomes[idx] {
            case .answered: return idx
            case .silent: continue
            case nil: if !headStartElapsed { return nil }
            }
        }
        return nil
    }
}

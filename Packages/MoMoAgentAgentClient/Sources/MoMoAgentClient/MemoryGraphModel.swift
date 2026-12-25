import Foundation

/// Separate Threads (projects, life, topics, ongoing matters) and People views of MoMo's derived memory graph.
public enum MemoryGraphScope: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case threads
    case people

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .threads: return String(localized: "主线")
        case .people: return String(localized: "人物")
        }
    }
}

/// Active recency window filter for the Memory Graph.
public enum MemoryGraphWindow: String, CaseIterable, Codable, Hashable, Sendable {
    case sevenDays = "7d"
    case thirtyDays = "30d"
    case all = "all"

    public var compactLabel: String {
        switch self {
        case .sevenDays: return String(localized: "7 天")
        case .thirtyDays: return String(localized: "30 天")
        case .all: return String(localized: "全部")
        }
    }

    public var menuLabel: String {
        switch self {
        case .sevenDays: return String(localized: "近 7 天")
        case .thirtyDays: return String(localized: "近 30 天")
        case .all: return String(localized: "全部")
        }
    }
}

/// Lifecycle status derived from note frontmatter/headers (unknown wire values decode gracefully to `nil`).
public enum MemoryGraphNodeStatus: String, CaseIterable, Codable, Hashable, Sendable {
    case active
    case waiting
    case done
    case archived

    public var displayLabel: String? {
        switch self {
        case .active: return nil
        case .waiting: return String(localized: "等待中")
        case .done: return String(localized: "已完成")
        case .archived: return String(localized: "已归档")
        }
    }
}

public struct MemoryGraphNode: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let memoryId: String
    public let kind: String
    public let label: String
    public let fullTitle: String
    public let mono: String?
    public let tone: String
    public let daysSinceActive: Int
    public let dateLabel: String
    public let activityHint: String
    public let summary: String
    public let status: MemoryGraphNodeStatus?

    public init(
        id: String,
        memoryId: String,
        kind: String,
        label: String,
        fullTitle: String,
        mono: String? = nil,
        tone: String = "sky",
        daysSinceActive: Int = 0,
        dateLabel: String = "今天",
        activityHint: String = "",
        summary: String = "",
        status: MemoryGraphNodeStatus? = nil
    ) {
        self.id = id
        self.memoryId = memoryId
        self.kind = kind
        self.label = label
        self.fullTitle = fullTitle
        self.mono = mono
        self.tone = tone
        self.daysSinceActive = daysSinceActive
        self.dateLabel = dateLabel
        self.activityHint = activityHint
        self.summary = summary
        self.status = status
    }

    private enum CodingKeys: String, CodingKey {
        case id, memoryId, kind, label, fullTitle, mono, tone
        case daysSinceActive, dateLabel, activityHint, summary, status
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        memoryId = try c.decode(String.self, forKey: .memoryId)
        kind = try c.decode(String.self, forKey: .kind)
        label = try c.decode(String.self, forKey: .label)
        fullTitle = try c.decode(String.self, forKey: .fullTitle)
        mono = try c.decodeIfPresent(String.self, forKey: .mono)
        tone = (try? c.decode(String.self, forKey: .tone)) ?? "sky"
        daysSinceActive = (try? c.decode(Int.self, forKey: .daysSinceActive)) ?? 0
        dateLabel = (try? c.decode(String.self, forKey: .dateLabel)) ?? "近期"
        activityHint = (try? c.decode(String.self, forKey: .activityHint)) ?? ""
        summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
        if let rawStatus = try c.decodeIfPresent(String.self, forKey: .status) {
            status = MemoryGraphNodeStatus(rawValue: rawStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        } else {
            status = nil
        }
    }

    public var isPerson: Bool { kind == "person" }
    public var isProject: Bool { kind == "project" }
    public var isLife: Bool { kind == "life" }
    public var isTopic: Bool { kind == "topic" }
    public var isThread: Bool { !isPerson }

    public var statusDisplayLabel: String? {
        status?.displayLabel
    }
}

public struct MemoryGraphEdge: Codable, Equatable, Sendable {
    public let a: String
    public let b: String
    public let rel: String
    public let w7d: Double
    public let w30d: Double
    public let wAll: Double
    public let evidence: String?
    public let lastDate: String?

    public init(
        a: String,
        b: String,
        rel: String,
        w7d: Double,
        w30d: Double,
        wAll: Double,
        evidence: String? = nil,
        lastDate: String? = nil
    ) {
        self.a = a
        self.b = b
        self.rel = rel
        self.w7d = w7d
        self.w30d = w30d
        self.wAll = wAll
        self.evidence = evidence
        self.lastDate = lastDate
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: MemoryGraphDynamicKey.self)
        a = try c.decode(String.self, forKey: MemoryGraphDynamicKey("a"))
        b = try c.decode(String.self, forKey: MemoryGraphDynamicKey("b"))
        rel = (try? c.decode(String.self, forKey: MemoryGraphDynamicKey("rel"))) ?? ""
        // Foundation's `.convertFromSnakeCase` capitalizes the letter after digits ("w_7d" -> "w7D").
        w7d = (try? c.decode(Double.self, forKey: MemoryGraphDynamicKey("w7d")))
            ?? (try? c.decode(Double.self, forKey: MemoryGraphDynamicKey("w7D")))
            ?? (try? c.decode(Double.self, forKey: MemoryGraphDynamicKey("w_7d")))
            ?? 0
        w30d = (try? c.decode(Double.self, forKey: MemoryGraphDynamicKey("w30d")))
            ?? (try? c.decode(Double.self, forKey: MemoryGraphDynamicKey("w30D")))
            ?? (try? c.decode(Double.self, forKey: MemoryGraphDynamicKey("w_30d")))
            ?? 0
        wAll = (try? c.decode(Double.self, forKey: MemoryGraphDynamicKey("wAll")))
            ?? (try? c.decode(Double.self, forKey: MemoryGraphDynamicKey("w_all")))
            ?? 0
        evidence = try? c.decodeIfPresent(String.self, forKey: MemoryGraphDynamicKey("evidence"))
        lastDate = (try? c.decodeIfPresent(String.self, forKey: MemoryGraphDynamicKey("lastDate")))
            ?? (try? c.decodeIfPresent(String.self, forKey: MemoryGraphDynamicKey("last_date")))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: MemoryGraphDynamicKey.self)
        try c.encode(a, forKey: MemoryGraphDynamicKey("a"))
        try c.encode(b, forKey: MemoryGraphDynamicKey("b"))
        try c.encode(rel, forKey: MemoryGraphDynamicKey("rel"))
        try c.encode(w7d, forKey: MemoryGraphDynamicKey("w7d"))
        try c.encode(w30d, forKey: MemoryGraphDynamicKey("w30d"))
        try c.encode(wAll, forKey: MemoryGraphDynamicKey("wAll"))
        try c.encodeIfPresent(evidence, forKey: MemoryGraphDynamicKey("evidence"))
        try c.encodeIfPresent(lastDate, forKey: MemoryGraphDynamicKey("lastDate"))
    }

    public func weight(for window: MemoryGraphWindow) -> Double {
        switch window {
        case .sevenDays: return w7d
        case .thirtyDays: return w30d
        case .all: return wAll
        }
    }
}

private struct MemoryGraphDynamicKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil
    init(_ s: String) { stringValue = s }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

public struct MemoryGraphHubBuckets: Codable, Equatable, Sendable {
    public let sevenDays: [String]
    public let thirtyDays: [String]
    public let all: [String]

    public init(sevenDays: [String] = [], thirtyDays: [String] = [], all: [String] = []) {
        self.sevenDays = sevenDays
        self.thirtyDays = thirtyDays
        self.all = all
    }

    private enum CodingKeys: String, CodingKey {
        case sevenDays = "7d"
        case thirtyDays = "30d"
        case all
    }

    public func ids(for window: MemoryGraphWindow) -> [String] {
        let primary: [String]
        switch window {
        case .sevenDays: primary = sevenDays
        case .thirtyDays: primary = thirtyDays
        case .all: primary = all
        }
        if !primary.isEmpty { return primary }
        if !thirtyDays.isEmpty { return thirtyDays }
        return all
    }
}

public struct MemoryGraphHubs: Codable, Equatable, Sendable {
    public let threads: MemoryGraphHubBuckets
    public let people: MemoryGraphHubBuckets

    public init(threads: MemoryGraphHubBuckets = .init(), people: MemoryGraphHubBuckets = .init()) {
        self.threads = threads
        self.people = people
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: MemoryGraphDynamicKey.self)
        // Accept v2 canonical `threads` and gracefully fall back to v1 `projects` for older Macs / disk caches.
        threads = (try? c.decode(MemoryGraphHubBuckets.self, forKey: MemoryGraphDynamicKey("threads")))
            ?? (try? c.decode(MemoryGraphHubBuckets.self, forKey: MemoryGraphDynamicKey("projects")))
            ?? .init()
        people = (try? c.decode(MemoryGraphHubBuckets.self, forKey: MemoryGraphDynamicKey("people")))
            ?? .init()
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: MemoryGraphDynamicKey.self)
        try c.encode(threads, forKey: MemoryGraphDynamicKey("threads"))
        try c.encode(people, forKey: MemoryGraphDynamicKey("people"))
    }

    public func ids(scope: MemoryGraphScope, window: MemoryGraphWindow) -> [String] {
        switch scope {
        case .threads: return threads.ids(for: window)
        case .people: return people.ids(for: window)
        }
    }
}

public struct MemoryGraphStats: Codable, Equatable, Sendable {
    public let entityNodes: Int
    public let totalEdges: Int
    public let activeEdges7d: Int

    public init(entityNodes: Int = 0, totalEdges: Int = 0, activeEdges7d: Int = 0) {
        self.entityNodes = entityNodes
        self.totalEdges = totalEdges
        self.activeEdges7d = activeEdges7d
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: MemoryGraphDynamicKey.self)
        entityNodes = (try? c.decode(Int.self, forKey: MemoryGraphDynamicKey("entityNodes")))
            ?? (try? c.decode(Int.self, forKey: MemoryGraphDynamicKey("entity_nodes"))) ?? 0
        totalEdges = (try? c.decode(Int.self, forKey: MemoryGraphDynamicKey("totalEdges")))
            ?? (try? c.decode(Int.self, forKey: MemoryGraphDynamicKey("total_edges"))) ?? 0
        activeEdges7d = (try? c.decode(Int.self, forKey: MemoryGraphDynamicKey("activeEdges7d")))
            ?? (try? c.decode(Int.self, forKey: MemoryGraphDynamicKey("activeEdges7D")))
            ?? (try? c.decode(Int.self, forKey: MemoryGraphDynamicKey("active_edges_7d")))
            ?? (try? c.decode(Int.self, forKey: MemoryGraphDynamicKey("activeEdges_7d"))) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: MemoryGraphDynamicKey.self)
        try c.encode(entityNodes, forKey: MemoryGraphDynamicKey("entityNodes"))
        try c.encode(totalEdges, forKey: MemoryGraphDynamicKey("totalEdges"))
        try c.encode(activeEdges7d, forKey: MemoryGraphDynamicKey("activeEdges7d"))
    }
}

public struct MemoryGraphOrbitEntry: Identifiable, Equatable, Sendable {
    public var id: String { node.id }
    public let node: MemoryGraphNode
    public let rel: String
    public let weight: Double
    public let evidence: String?
    public let lastDate: String?

    public init(
        node: MemoryGraphNode,
        rel: String,
        weight: Double,
        evidence: String? = nil,
        lastDate: String? = nil
    ) {
        self.node = node
        self.rel = rel
        self.weight = weight
        self.evidence = evidence
        self.lastDate = lastDate
    }
}

/// Complete derived Threads & People graph snapshot returned by `GET /v1/memories/graph`.
public struct MemoryGraphSnapshot: Codable, Equatable, Sendable {
    public let version: Int
    public let generatedAt: String
    public let watermark: String
    public let workspaceId: UUID?
    public let hubs: MemoryGraphHubs
    public let nodes: [String: MemoryGraphNode]
    public let edges: [MemoryGraphEdge]
    public let stats: MemoryGraphStats?

    public init(
        version: Int = 2,
        generatedAt: String = "",
        watermark: String = "",
        workspaceId: UUID? = nil,
        hubs: MemoryGraphHubs = .init(),
        nodes: [String: MemoryGraphNode] = [:],
        edges: [MemoryGraphEdge] = [],
        stats: MemoryGraphStats? = nil
    ) {
        self.version = version
        self.generatedAt = generatedAt
        self.watermark = watermark
        self.workspaceId = workspaceId
        self.hubs = hubs
        self.nodes = nodes
        self.edges = edges
        self.stats = stats
    }

    public var isEmpty: Bool { nodes.isEmpty }

    public func hubNodes(scope: MemoryGraphScope, window: MemoryGraphWindow) -> [MemoryGraphNode] {
        let preferred = hubs.ids(scope: scope, window: window).compactMap { nodes[$0] }
        if !preferred.isEmpty { return preferred }
        // Fallback when hubs list is empty for a narrow scope.
        let matching = nodes.values.filter { scope == .people ? $0.isPerson : !$0.isPerson }
        return matching.sorted {
            if $0.daysSinceActive != $1.daysSinceActive { return $0.daysSinceActive < $1.daysSinceActive }
            return $0.label < $1.label
        }.prefix(6).map { $0 }
    }

    private func incidentEntries(
        for centerID: String,
        window: MemoryGraphWindow,
        fallbackAll: Bool
    ) -> [MemoryGraphOrbitEntry] {
        var result: [MemoryGraphOrbitEntry] = []
        result.reserveCapacity(16)
        for edge in edges {
            let otherID: String
            if edge.a == centerID {
                otherID = edge.b
            } else if edge.b == centerID {
                otherID = edge.a
            } else {
                continue
            }
            guard let other = nodes[otherID] else { continue }
            let weight = fallbackAll ? edge.wAll : edge.weight(for: window)
            if !fallbackAll {
                if window == .sevenDays, weight < 0.8, other.daysSinceActive > 10 { continue }
                if window == .thirtyDays, weight < 0.6, other.daysSinceActive > 35 { continue }
            }
            guard weight > 0.1 else { continue }
            result.append(
                MemoryGraphOrbitEntry(
                    node: other,
                    rel: edge.rel,
                    weight: weight,
                    evidence: edge.evidence,
                    lastDate: edge.lastDate
                )
            )
        }
        return result
    }

    /// Computes a balanced 1-hop radial orbit (up to `limit` neighbors) so Person orbits
    /// preserve Projects/Life alongside peers and Project orbits preserve People alongside sub-tracks.
    public func orbit(
        for centerID: String,
        window: MemoryGraphWindow,
        limit: Int = 6
    ) -> (entries: [MemoryGraphOrbitEntry], totalCount: Int) {
        guard let center = nodes[centerID] else { return ([], 0) }
        var candidates = incidentEntries(for: centerID, window: window, fallbackAll: false)

        // Fallback to all-time edges if the narrow window yields zero neighbors for a selected node.
        if candidates.isEmpty, window != .all {
            candidates = incidentEntries(for: centerID, window: window, fallbackAll: true)
        }

        candidates.sort { lhs, rhs in
            if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
            if lhs.node.daysSinceActive != rhs.node.daysSinceActive {
                return lhs.node.daysSinceActive < rhs.node.daysSinceActive
            }
            return lhs.node.label < rhs.node.label
        }

        let totalCount = candidates.count
        guard totalCount > limit else {
            return (candidates, totalCount)
        }

        let people = candidates.filter { $0.node.isPerson }
        let nonPeople = candidates.filter { !$0.node.isPerson }
        let primaryCap = max(1, limit / 2)
        var picked: [MemoryGraphOrbitEntry] = center.isPerson
            ? Array(nonPeople.prefix(primaryCap)) + Array(people.prefix(limit - primaryCap))
            : Array(people.prefix(primaryCap)) + Array(nonPeople.prefix(limit - primaryCap))

        var used = Set(picked.map(\.id))
        for item in candidates where picked.count < limit {
            if used.insert(item.id).inserted {
                picked.append(item)
            }
        }
        picked.sort { lhs, rhs in
            if lhs.weight != rhs.weight { return lhs.weight > rhs.weight }
            if lhs.node.daysSinceActive != rhs.node.daysSinceActive {
                return lhs.node.daysSinceActive < rhs.node.daysSinceActive
            }
            return lhs.node.label < rhs.node.label
        }
        return (Array(picked.prefix(limit)), totalCount)
    }
}

/// Wire response for `GET /v1/memories/graph`, supporting fast `unchanged` watermark replies.
public struct MemoryGraphResponse: Decodable, Equatable, Sendable {
    public let version: Int
    public let unchanged: Bool
    public let watermark: String
    public let workspaceId: UUID?
    public let snapshot: MemoryGraphSnapshot?

    private enum CodingKeys: String, CodingKey {
        case version
        case unchanged
        case watermark
        case workspaceId
        case generatedAt
        case hubs
        case nodes
        case edges
        case stats
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decode(Int.self, forKey: .version)) ?? 1
        unchanged = (try? c.decode(Bool.self, forKey: .unchanged)) ?? false
        watermark = (try? c.decode(String.self, forKey: .watermark)) ?? ""
        workspaceId = try? c.decode(UUID.self, forKey: .workspaceId)
        if unchanged {
            snapshot = nil
        } else {
            let generatedAt = (try? c.decode(String.self, forKey: .generatedAt)) ?? ""
            let hubs = (try? c.decode(MemoryGraphHubs.self, forKey: .hubs)) ?? .init()
            let nodes = (try? c.decode([String: MemoryGraphNode].self, forKey: .nodes)) ?? [:]
            let edges = (try? c.decode([MemoryGraphEdge].self, forKey: .edges)) ?? []
            let stats = try? c.decode(MemoryGraphStats.self, forKey: .stats)
            snapshot = MemoryGraphSnapshot(
                version: version,
                generatedAt: generatedAt,
                watermark: watermark,
                workspaceId: workspaceId,
                hubs: hubs,
                nodes: nodes,
                edges: edges,
                stats: stats
            )
        }
    }
}

/// Pure, cycle-free navigation state machine for Ego-Orbit graph walking.
public struct MemoryGraphWalkState: Equatable, Sendable {
    public var scope: MemoryGraphScope
    public var window: MemoryGraphWindow
    public var centerID: String?
    public var walkHistory: [String]
    public var inspectedEdgeTargetID: String?

    public init(
        scope: MemoryGraphScope = .threads,
        window: MemoryGraphWindow = .sevenDays,
        centerID: String? = nil,
        walkHistory: [String] = [],
        inspectedEdgeTargetID: String? = nil
    ) {
        self.scope = scope
        self.window = window
        self.centerID = centerID
        self.walkHistory = walkHistory
        self.inspectedEdgeTargetID = inspectedEdgeTargetID
    }

    public var previousNodeID: String? { walkHistory.last }

    public mutating func toggleEdgeInspection(_ targetID: String) {
        inspectedEdgeTargetID = (inspectedEdgeTargetID == targetID) ? nil : targetID
    }

    public mutating func clearEdgeInspection() {
        inspectedEdgeTargetID = nil
    }

    public mutating func align(with snapshot: MemoryGraphSnapshot) {
        if let centerID, snapshot.nodes[centerID] != nil {
            walkHistory = walkHistory.filter { snapshot.nodes[$0] != nil && $0 != centerID }
            if let inspected = inspectedEdgeTargetID, snapshot.nodes[inspected] == nil {
                inspectedEdgeTargetID = nil
            }
            return
        }
        walkHistory = []
        inspectedEdgeTargetID = nil
        centerID = snapshot.hubNodes(scope: scope, window: window).first?.id
            ?? snapshot.nodes.keys.sorted().first
    }

    /// Walks smoothly to `targetID`. If `targetID` is already in `walkHistory`,
    /// rewinds the trail back to that point to eliminate A <-> B infinite recursion.
    public mutating func walkTo(_ targetID: String, in snapshot: MemoryGraphSnapshot) {
        guard snapshot.nodes[targetID] != nil, targetID != centerID else { return }
        if let rewindIndex = walkHistory.firstIndex(of: targetID) {
            walkHistory = Array(walkHistory.prefix(rewindIndex))
        } else if let current = centerID {
            walkHistory.append(current)
        }
        centerID = targetID
        inspectedEdgeTargetID = nil
    }

    @discardableResult
    public mutating func stepBack() -> Bool {
        guard let previous = walkHistory.popLast() else { return false }
        centerID = previous
        inspectedEdgeTargetID = nil
        return true
    }

    public mutating func selectHub(_ hubID: String, in snapshot: MemoryGraphSnapshot) {
        guard snapshot.nodes[hubID] != nil else { return }
        walkHistory = []
        centerID = hubID
        inspectedEdgeTargetID = nil
    }

    public mutating func switchScope(_ newScope: MemoryGraphScope, in snapshot: MemoryGraphSnapshot) {
        guard scope != newScope else { return }
        scope = newScope
        walkHistory = []
        inspectedEdgeTargetID = nil
        centerID = snapshot.hubNodes(scope: newScope, window: window).first?.id
            ?? snapshot.nodes.keys.sorted().first
    }

    public mutating func switchWindow(_ newWindow: MemoryGraphWindow, in snapshot: MemoryGraphSnapshot) {
        guard window != newWindow else { return }
        window = newWindow
        inspectedEdgeTargetID = nil
        if let centerID, snapshot.nodes[centerID] != nil {
            return
        }
        walkHistory = []
        centerID = snapshot.hubNodes(scope: scope, window: newWindow).first?.id
    }
}

import XCTest
@testable import MoMoAgentClient

final class MemoryGraphModelTests: XCTestCase {
    private func makeSnapshot() -> MemoryGraphSnapshot {
        let nodes: [String: MemoryGraphNode] = [
            "projects/alpha.md": MemoryGraphNode(
                id: "projects/alpha.md",
                memoryId: "momo-page-alpha",
                kind: "project",
                label: "Alpha 平台",
                fullTitle: "Alpha 平台 · 产研总览",
                tone: "sky",
                daysSinceActive: 0,
                dateLabel: "今天",
                summary: "核心主线推进中"
            ),
            "projects/poc.md": MemoryGraphNode(
                id: "projects/poc.md",
                memoryId: "momo-page-poc",
                kind: "project",
                label: "星火 POC",
                fullTitle: "星火 POC",
                tone: "lavender",
                daysSinceActive: 1,
                dateLabel: "昨天",
                summary: "行业试点"
            ),
            "topics/eval.md": MemoryGraphNode(
                id: "topics/eval.md",
                memoryId: "momo-page-eval",
                kind: "topic",
                label: "质量评测",
                fullTitle: "质量评测体系",
                tone: "mint",
                daysSinceActive: 2,
                dateLabel: "12/20",
                summary: "周度盲标"
            ),
            "people/a.md": MemoryGraphNode(id: "people/a.md", memoryId: "momo-page-a", kind: "person", label: "林青", fullTitle: "林青", mono: "林", tone: "peach", daysSinceActive: 0),
            "people/b.md": MemoryGraphNode(id: "people/b.md", memoryId: "momo-page-b", kind: "person", label: "陆沉", fullTitle: "陆沉", mono: "陆", tone: "sky", daysSinceActive: 0),
            "people/c.md": MemoryGraphNode(id: "people/c.md", memoryId: "momo-page-c", kind: "person", label: "周明", fullTitle: "周明", mono: "周", tone: "mint", daysSinceActive: 1),
            "people/d.md": MemoryGraphNode(id: "people/d.md", memoryId: "momo-page-d", kind: "person", label: "陈悦", fullTitle: "陈悦", mono: "陈", tone: "rose", daysSinceActive: 1),
            "people/e.md": MemoryGraphNode(id: "people/e.md", memoryId: "momo-page-e", kind: "person", label: "宋敏", fullTitle: "宋敏", mono: "宋", tone: "butter", daysSinceActive: 2),
        ]
        // Person A has 4 high-weight peers AND 2 lower-weight projects: balanced orbit MUST still include projects!
        let edges: [MemoryGraphEdge] = [
            MemoryGraphEdge(a: "people/a.md", b: "people/b.md", rel: "同场录音", w7d: 18, w30d: 20, wAll: 22),
            MemoryGraphEdge(a: "people/a.md", b: "people/c.md", rel: "工程协作", w7d: 16, w30d: 18, wAll: 20),
            MemoryGraphEdge(a: "people/a.md", b: "people/d.md", rel: "客户协同", w7d: 14, w30d: 16, wAll: 18),
            MemoryGraphEdge(a: "people/a.md", b: "people/e.md", rel: "常一起协作", w7d: 12, w30d: 14, wAll: 16),
            MemoryGraphEdge(a: "people/a.md", b: "projects/alpha.md", rel: "统筹推进", w7d: 8, w30d: 10, wAll: 12),
            MemoryGraphEdge(a: "people/a.md", b: "projects/poc.md", rel: "客户交付", w7d: 7, w30d: 9, wAll: 11),
            MemoryGraphEdge(a: "people/a.md", b: "topics/eval.md", rel: "质量评测", w7d: 6, w30d: 8, wAll: 10),
        ]
        return MemoryGraphSnapshot(
            version: 2,
            generatedAt: "2026-12-22",
            watermark: "v2:2026-12-22:abc123",
            hubs: MemoryGraphHubs(
                threads: MemoryGraphHubBuckets(sevenDays: ["projects/alpha.md", "projects/poc.md", "topics/eval.md"], thirtyDays: ["projects/alpha.md"], all: ["projects/alpha.md"]),
                people: MemoryGraphHubBuckets(sevenDays: ["people/a.md", "people/b.md"], thirtyDays: ["people/a.md"], all: ["people/a.md"])
            ),
            nodes: nodes,
            edges: edges,
            stats: MemoryGraphStats(entityNodes: nodes.count, totalEdges: edges.count, activeEdges7d: edges.count)
        )
    }

    func testBalancedOrbitIncludesBothProjectsAndPeersForPersonCenter() {
        let snap = makeSnapshot()
        let result = snap.orbit(for: "people/a.md", window: .sevenDays, limit: 6)

        XCTAssertEqual(result.totalCount, 7)
        XCTAssertEqual(result.entries.count, 6)
        let projectAndTopicCount = result.entries.filter { !$0.node.isPerson }.count
        let peerCount = result.entries.filter { $0.node.isPerson }.count
        XCTAssertEqual(projectAndTopicCount, 3)
        XCTAssertEqual(peerCount, 3)
    }

    func testCycleFreeWalkRewindsInsteadOfRecursingInfinitely() {
        let snap = makeSnapshot()
        var walk = MemoryGraphWalkState(scope: .people, window: .sevenDays)
        walk.align(with: snap)
        XCTAssertEqual(walk.centerID, "people/a.md")
        XCTAssertEqual(walk.walkHistory, [])

        // A -> B -> C
        walk.walkTo("people/b.md", in: snap)
        XCTAssertEqual(walk.centerID, "people/b.md")
        XCTAssertEqual(walk.walkHistory, ["people/a.md"])

        walk.walkTo("people/c.md", in: snap)
        XCTAssertEqual(walk.centerID, "people/c.md")
        XCTAssertEqual(walk.walkHistory, ["people/a.md", "people/b.md"])

        // Ping-pong back to B rewinds cleanly instead of pushing C -> B
        walk.walkTo("people/b.md", in: snap)
        XCTAssertEqual(walk.centerID, "people/b.md")
        XCTAssertEqual(walk.walkHistory, ["people/a.md"])

        // Ping-pong back to A collapses trail to empty
        walk.walkTo("people/a.md", in: snap)
        XCTAssertEqual(walk.centerID, "people/a.md")
        XCTAssertEqual(walk.walkHistory, [])
        XCTAssertFalse(walk.stepBack())
    }

    func testWalkStateEdgeInspectionTogglesAndResetsOnNavigation() {
        let snap = makeSnapshot()
        var walk = MemoryGraphWalkState(scope: .people, window: .sevenDays)
        walk.align(with: snap)

        walk.toggleEdgeInspection("projects/alpha.md")
        XCTAssertEqual(walk.inspectedEdgeTargetID, "projects/alpha.md")

        // Tapping same edge again dismisses inspection
        walk.toggleEdgeInspection("projects/alpha.md")
        XCTAssertNil(walk.inspectedEdgeTargetID)

        // Navigating clears edge inspection automatically
        walk.toggleEdgeInspection("people/b.md")
        walk.walkTo("people/b.md", in: snap)
        XCTAssertNil(walk.inspectedEdgeTargetID)

        walk.toggleEdgeInspection("people/a.md")
        XCTAssertTrue(walk.stepBack())
        XCTAssertNil(walk.inspectedEdgeTargetID)

        walk.toggleEdgeInspection("people/b.md")
        walk.switchWindow(.thirtyDays, in: snap)
        XCTAssertNil(walk.inspectedEdgeTargetID)

        walk.toggleEdgeInspection("people/b.md")
        walk.switchScope(.threads, in: snap)
        XCTAssertNil(walk.inspectedEdgeTargetID)

        // Aligning against a refreshed snapshot where the inspected node disappeared clears it
        walk.toggleEdgeInspection("deleted/node.md")
        walk.align(with: snap)
        XCTAssertNil(walk.inspectedEdgeTargetID)
    }

    func testWireDecodingFullAndUnchangedResponses() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        let fullJSON = """
        {
          "version": 2,
          "unchanged": false,
          "generated_at": "2026-12-22",
          "watermark": "v2:2026-12-22:abc123",
          "workspace_id": "11111111-1111-1111-1111-111111111111",
          "hubs": {
            "threads": { "7d": ["projects/p1.md", "travel/kyoto.md"], "30d": ["projects/p1.md"], "all": ["projects/p1.md"] },
            "people": { "7d": ["people/u1.md"], "30d": ["people/u1.md"], "all": ["people/u1.md"] }
          },
          "nodes": {
            "projects/p1.md": {
              "id": "projects/p1.md",
              "memory_id": "momo-page-1",
              "kind": "project",
              "label": "星火",
              "full_title": "星火项目",
              "mono": null,
              "tone": "sky",
              "days_since_active": 0,
              "date_label": "今天",
              "activity_hint": "今日待办 2 项",
              "summary": "进行中",
              "status": "waiting"
            },
            "travel/kyoto.md": {
              "id": "travel/kyoto.md",
              "memory_id": "momo-page-3",
              "kind": "matter",
              "label": "京都红叶行程",
              "full_title": "京都红叶行程",
              "mono": null,
              "tone": "peach",
              "days_since_active": 1,
              "date_label": "昨天",
              "activity_hint": "",
              "summary": "家庭出行计划"
            },
            "people/u1.md": {
              "id": "people/u1.md",
              "memory_id": "momo-page-2",
              "kind": "person",
              "label": "林青",
              "full_title": "林青 · 统筹",
              "mono": "林",
              "tone": "peach",
              "days_since_active": 0,
              "date_label": "今天",
              "activity_hint": "近7天私聊 12 条",
              "summary": "统筹推进",
              "status": "future_unknown_status"
            }
          },
          "edges": [
            {
              "a": "people/u1.md",
              "b": "projects/p1.md",
              "rel": "统筹推进",
              "w_7d": 12.5,
              "w_30d": 12.5,
              "w_all": 14.0,
              "evidence": "[今日待办] 与林青对齐星火项目里程碑",
              "last_date": "今天"
            }
          ],
          "stats": { "entity_nodes": 3, "total_edges": 1, "active_edges_7d": 1 }
        }
        """
        let full = try decoder.decode(MemoryGraphResponse.self, from: Data(fullJSON.utf8))
        XCTAssertFalse(full.unchanged)
        let snap = try XCTUnwrap(full.snapshot)
        XCTAssertEqual(snap.version, 2)
        XCTAssertEqual(snap.hubNodes(scope: .threads, window: .sevenDays).map(\.id), ["projects/p1.md", "travel/kyoto.md"])
        XCTAssertTrue(snap.nodes["travel/kyoto.md"]?.isThread == true)
        XCTAssertEqual(snap.nodes["projects/p1.md"]?.status, .waiting)
        XCTAssertEqual(snap.nodes["projects/p1.md"]?.statusDisplayLabel, "等待中")
        XCTAssertNil(snap.nodes["people/u1.md"]?.status)
        XCTAssertNil(snap.nodes["people/u1.md"]?.statusDisplayLabel)
        XCTAssertEqual(snap.nodes["people/u1.md"]?.activityHint, "近7天私聊 12 条")
        XCTAssertEqual(snap.edges.first?.w7d, 12.5)
        XCTAssertEqual(snap.edges.first?.w30d, 12.5)
        XCTAssertEqual(snap.edges.first?.wAll, 14.0)
        XCTAssertEqual(snap.edges.first?.evidence, "[今日待办] 与林青对齐星火项目里程碑")
        XCTAssertEqual(snap.edges.first?.lastDate, "今天")
        XCTAssertEqual(snap.stats?.activeEdges7d, 1)
        let orbit = snap.orbit(for: "projects/p1.md", window: .sevenDays)
        XCTAssertEqual(orbit.entries.first?.evidence, "[今日待办] 与林青对齐星火项目里程碑")
        XCTAssertEqual(orbit.entries.first?.lastDate, "今天")

        // Verify disk-cache round-trip using standard JSONEncoder / JSONDecoder.
        let cachedData = try JSONEncoder().encode(snap)
        let roundTripped = try JSONDecoder().decode(MemoryGraphSnapshot.self, from: cachedData)
        XCTAssertEqual(roundTripped, snap)

        // Legacy v1 wire / disk payloads using `hubs.projects` decode cleanly into `hubs.threads`.
        let legacyV1JSON = """
        {
          "version": 1,
          "unchanged": false,
          "generated_at": "2026-12-21",
          "watermark": "v1:2026-12-21:old",
          "hubs": {
            "projects": { "7d": ["projects/p1.md"], "30d": ["projects/p1.md"], "all": ["projects/p1.md"] },
            "people": { "7d": ["people/u1.md"], "30d": ["people/u1.md"], "all": ["people/u1.md"] }
          },
          "nodes": {
            "projects/p1.md": { "id": "projects/p1.md", "memory_id": "m1", "kind": "project", "label": "星火", "full_title": "星火" },
            "people/u1.md": { "id": "people/u1.md", "memory_id": "m2", "kind": "person", "label": "林青", "full_title": "林青" }
          },
          "edges": []
        }
        """
        let legacyDecoded = try decoder.decode(MemoryGraphResponse.self, from: Data(legacyV1JSON.utf8))
        let legacySnap = try XCTUnwrap(legacyDecoded.snapshot)
        XCTAssertEqual(legacySnap.hubs.ids(scope: .threads, window: .sevenDays), ["projects/p1.md"])

        let unchangedJSON = """
        { "version": 2, "unchanged": true, "watermark": "v2:2026-12-22:abc123" }
        """
        let unchanged = try decoder.decode(MemoryGraphResponse.self, from: Data(unchangedJSON.utf8))
        XCTAssertTrue(unchanged.unchanged)
        XCTAssertNil(unchanged.snapshot)
        XCTAssertEqual(unchanged.watermark, "v2:2026-12-22:abc123")
    }
}

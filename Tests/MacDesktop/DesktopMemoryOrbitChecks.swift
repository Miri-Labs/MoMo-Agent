import AppKit
import Foundation
import MoMoAgentClient
import SwiftUI

@main
enum DesktopMemoryOrbitChecks {
    private static func makeMemory(id: String, path: String?, kind: String = "project", text: String = "# Title\nBody") -> ContextMemory {
        var payload: [String: Any] = [
            "id": id,
            "text": text,
            "kind": kind,
            "basis": "observed",
            "status": "active",
            "revision": 1,
            "evidence": [],
        ]
        if let path {
            payload["path"] = path
        }
        let data = try! JSONSerialization.data(withJSONObject: payload)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try! decoder.decode(ContextMemory.self, from: data)
    }

    private static func makeSnapshot() -> MemoryGraphSnapshot {
        let projectA = MemoryGraphNode(
            id: "projects/alpha.md",
            memoryId: "mem-alpha",
            kind: "project",
            label: "Alpha",
            fullTitle: "Alpha Project",
            tone: "sky",
            daysSinceActive: 0,
            dateLabel: "今天",
            activityHint: "近 7 天活跃",
            summary: "桌面端与手机端记忆对齐"
        )
        let personB = MemoryGraphNode(
            id: "people/alice.md",
            memoryId: "mem-alice",
            kind: "person",
            label: "Alice",
            fullTitle: "Alice Chen",
            mono: "A",
            tone: "mint",
            daysSinceActive: 1,
            dateLabel: "昨天",
            activityHint: "共同参与 Alpha",
            summary: "负责客户端交互评审"
        )
        let lifeC = MemoryGraphNode(
            id: "life/running.md",
            memoryId: "mem-life",
            kind: "life",
            label: "晨跑",
            fullTitle: "晨跑习惯",
            tone: "rose",
            daysSinceActive: 2,
            dateLabel: "2 天前",
            summary: "本周已完成 3 次"
        )
        let topicD = MemoryGraphNode(
            id: "topics/swiftui.md",
            memoryId: "mem-topic",
            kind: "topic",
            label: "SwiftUI",
            fullTitle: "SwiftUI 布局笔记",
            tone: "lavender",
            daysSinceActive: 3,
            dateLabel: "3 天前"
        )
        let edgeAB = MemoryGraphEdge(
            a: projectA.id,
            b: personB.id,
            rel: "协作",
            w7d: 2.0,
            w30d: 3.0,
            wAll: 4.0,
            evidence: "昨天在评审会讨论了记忆图谱交互",
            lastDate: "昨天"
        )
        let edgeAC = MemoryGraphEdge(
            a: projectA.id,
            b: lifeC.id,
            rel: "并行",
            w7d: 1.2,
            w30d: 1.5,
            wAll: 2.0,
            evidence: "同一周记录",
            lastDate: "2 天前"
        )
        let edgeAD = MemoryGraphEdge(
            a: projectA.id,
            b: topicD.id,
            rel: "技术栈",
            w7d: 1.5,
            w30d: 2.0,
            wAll: 2.5,
            evidence: "复用 ClientUI",
            lastDate: "3 天前"
        )
        return MemoryGraphSnapshot(
            version: 2,
            generatedAt: "2026-12-24T10:00:00Z",
            watermark: "wm-test-1",
            hubs: MemoryGraphHubs(
                threads: MemoryGraphHubBuckets(sevenDays: [projectA.id, lifeC.id], thirtyDays: [projectA.id], all: [projectA.id]),
                people: MemoryGraphHubBuckets(sevenDays: [personB.id], thirtyDays: [personB.id], all: [personB.id])
            ),
            nodes: [
                projectA.id: projectA,
                personB.id: personB,
                lifeC.id: lifeC,
                topicD.id: topicD,
            ],
            edges: [edgeAB, edgeAC, edgeAD],
            stats: MemoryGraphStats(entityNodes: 4, totalEdges: 3, activeEdges7d: 3)
        )
    }

    @MainActor
    private static func verifyRenderedSize<V: View>(_ view: V, frame: CGRect, label: String) {
        let host = NSHostingView(rootView: view)
        host.frame = frame
        let window = NSWindow(
            contentRect: frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.displayIfNeeded()
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        precondition(
            host.bounds.width == frame.width && host.bounds.height == frame.height && host.fittingSize.width > 0 && host.fittingSize.height > 0,
            "Expected non-zero layout for \(label), got fittingSize=\(host.fittingSize)"
        )
    }

    @MainActor
    static func main() {
        _ = NSApplication.shared

        // 1. Responsive orbit geometry preserves iOS compact ratios, scales on wide macOS, and clamps short heights.
        let compact = MemoryOrbitGeometry.ellipseRadii(for: CGSize(width: 393, height: 500))
        precondition(compact.rx <= 116 && compact.rx >= 78, "Compact portrait rx out of bounds: \(compact.rx)")
        precondition(compact.ry <= 142 && compact.ry >= 92, "Compact portrait ry out of bounds: \(compact.ry)")
        precondition(compact.edgeMargin == 16)

        let wide = MemoryOrbitGeometry.ellipseRadii(for: CGSize(width: 960, height: 680))
        precondition(wide.rx > compact.rx && wide.rx <= 240, "Desktop wide rx should expand cleanly: \(wide.rx)")
        precondition(wide.ry > compact.ry && wide.ry <= 185, "Desktop wide ry should expand cleanly: \(wide.ry)")
        precondition(wide.edgeMargin == 24)

        let shortCanvas = CGSize(width: 760, height: 200)
        let shortRadii = MemoryOrbitGeometry.ellipseRadii(for: shortCanvas)
        precondition(shortRadii.ry <= shortCanvas.height * 0.48 - MemoryOrbitGeometry.verticalNodeMargin + 0.01,
                     "Short desktop window ry must respect vertical clearance, got \(shortRadii.ry)")

        // 2. Orbit angles & point clamping keep top/bottom/side nodes safely inside canvas bounds.
        for count in 0...6 {
            precondition(MemoryOrbitGeometry.orbitAngles(count: count).count == count)
        }
        precondition(MemoryOrbitGeometry.orbitAngles(count: 10).count == 6)

        let snapshot = makeSnapshot()
        let projectNode = snapshot.nodes["projects/alpha.md"]!
        let personNode = snapshot.nodes["people/alice.md"]!
        let centerShort = CGPoint(x: shortCanvas.width * 0.5, y: shortCanvas.height * 0.48)
        for angle in MemoryOrbitGeometry.orbitAngles(count: 6) {
            let pt = MemoryOrbitGeometry.orbitPoint(
                angle: angle,
                center: centerShort,
                radii: shortRadii,
                canvasSize: shortCanvas,
                node: projectNode
            )
            precondition(
                pt.y >= MemoryOrbitGeometry.verticalNodeMargin && pt.y <= shortCanvas.height - MemoryOrbitGeometry.verticalNodeMargin,
                "Orbit point y=\(pt.y) escaped vertical clearance on short canvas"
            )
            let halfW = MemoryOrbitGeometry.estimatedOrbitHalfWidth(for: projectNode)
            precondition(
                pt.x >= shortRadii.edgeMargin + halfW && pt.x <= shortCanvas.width - shortRadii.edgeMargin - halfW,
                "Orbit point x=\(pt.x) escaped horizontal clearance"
            )
        }

        // 3. Orbit half-width estimates distinguish person avatars, CJK vs ASCII labels, and 148pt cap.
        precondition(MemoryOrbitGeometry.estimatedOrbitHalfWidth(for: personNode) == 32)
        let asciiNode = MemoryGraphNode(id: "p/a", memoryId: "1", kind: "project", label: "ABCDE", fullTitle: "ABCDE")
        let cjkNode = MemoryGraphNode(id: "p/c", memoryId: "2", kind: "project", label: "中文项目名", fullTitle: "中文项目名")
        let longNode = MemoryGraphNode(id: "p/l", memoryId: "3", kind: "project", label: String(repeating: "超长名称", count: 8), fullTitle: "Long")
        precondition(MemoryOrbitGeometry.estimatedOrbitHalfWidth(for: cjkNode) > MemoryOrbitGeometry.estimatedOrbitHalfWidth(for: asciiNode))
        precondition(MemoryOrbitGeometry.estimatedOrbitHalfWidth(for: longNode) == 74)

        // 4. Memory ID resolution: direct ID, normalized path fallback, non-empty fallback when missing from local list, and nil for empty orphan.
        let memDirect = makeMemory(id: "mem-alpha", path: "projects/alpha.md")
        let memByPath = makeMemory(id: "actual-id-for-alice", path: "/People/Alice.md")
        let remoteOnlyNode = MemoryGraphNode(id: "topics/remote.md", memoryId: "mem-remote-only", kind: "topic", label: "Remote", fullTitle: "Remote")
        let orphanNode = MemoryGraphNode(id: "topics/ghost.md", memoryId: "", kind: "topic", label: "Ghost", fullTitle: "Ghost")

        precondition(MemoryOrbitGeometry.resolveMemoryID(for: projectNode, in: [memDirect, memByPath]) == "mem-alpha")
        precondition(MemoryOrbitGeometry.resolveMemoryID(for: personNode, in: [memDirect, memByPath]) == "actual-id-for-alice")
        precondition(MemoryOrbitGeometry.resolveMemoryID(for: remoteOnlyNode, in: [memDirect, memByPath]) == "mem-remote-only")
        precondition(MemoryOrbitGeometry.resolveMemoryID(for: orphanNode, in: [memDirect, memByPath]) == nil)

        // 5. Thread symbol mapping matches iOS category semantics.
        precondition(MemoryOrbitGeometry.threadSymbolName(for: projectNode) == "folder.fill")
        precondition(MemoryOrbitGeometry.threadSymbolName(for: snapshot.nodes["life/running.md"]!) == "heart.fill")
        precondition(MemoryOrbitGeometry.threadSymbolName(for: snapshot.nodes["topics/swiftui.md"]!) == "book.closed.fill")
        precondition(MemoryOrbitGeometry.threadSymbolName(for: personNode) == "doc.text.fill")

        // 6. Walk state machine: align, edge inspection, cycle-free walk, step back, scope switch.
        var walk = MemoryGraphWalkState(scope: .threads, window: .sevenDays)
        walk.align(with: snapshot)
        precondition(walk.centerID == "projects/alpha.md")
        walk.toggleEdgeInspection("people/alice.md")
        precondition(walk.inspectedEdgeTargetID == "people/alice.md")
        walk.toggleEdgeInspection("people/alice.md")
        precondition(walk.inspectedEdgeTargetID == nil)

        walk.toggleEdgeInspection("people/alice.md")
        walk.walkTo("people/alice.md", in: snapshot)
        precondition(walk.centerID == "people/alice.md")
        precondition(walk.previousNodeID == "projects/alpha.md")
        precondition(walk.inspectedEdgeTargetID == nil)
        walk.walkTo("projects/alpha.md", in: snapshot)
        precondition(walk.centerID == "projects/alpha.md")
        precondition(walk.walkHistory.isEmpty)
        precondition(!walk.stepBack())

        walk.switchScope(.people, in: snapshot)
        precondition(walk.scope == .people && walk.centerID == "people/alice.md")

        // 7. Non-vacuous macOS NSHostingView render checks across populated, loading, failure, and empty states.
        let stageFrame = CGRect(x: 0, y: 0, width: 760, height: 560)
        verifyRenderedSize(
            MemoryOrbitGraphSurface(
                snapshot: snapshot,
                memories: [memDirect, memByPath],
                isRefreshing: false,
                failure: nil,
                unsupported: false,
                walk: .constant(walk),
                showsTopBar: false,
                onRefresh: {},
                onOpenNote: { _ in }
            ),
            frame: stageFrame,
            label: "populated orbit graph"
        )
        verifyRenderedSize(
            MemoryOrbitGraphSurface(
                snapshot: nil,
                memories: [],
                isRefreshing: true,
                failure: nil,
                unsupported: false,
                walk: .constant(walk),
                showsTopBar: false,
                onRefresh: {},
                onOpenNote: { _ in }
            ),
            frame: stageFrame,
            label: "loading orbit graph"
        )
        verifyRenderedSize(
            MemoryOrbitGraphSurface(
                snapshot: nil,
                memories: [],
                isRefreshing: false,
                failure: "连接失败",
                unsupported: false,
                walk: .constant(walk),
                showsTopBar: false,
                onRefresh: {},
                onOpenNote: { _ in }
            ),
            frame: stageFrame,
            label: "failure orbit graph"
        )
        verifyRenderedSize(
            MemoryOrbitGraphSurface(
                snapshot: nil,
                memories: [],
                isRefreshing: false,
                failure: nil,
                unsupported: false,
                walk: .constant(walk),
                showsTopBar: false,
                onRefresh: {},
                onOpenNote: { _ in }
            ),
            frame: stageFrame,
            label: "empty orbit graph"
        )

        print("PASS: DesktopMemoryOrbitChecks")
    }
}

import SwiftUI
import MoMoAgentClient

/// Native iOS Ego-Centric Orbit Walk view for MoMo's derived Threads & People Memory Graphs.
struct MemoryOrbitGraphView: View {
    let sync: PhoneContextSync
    let taskStore: RemoteTaskStore?
    let initialScope: MemoryGraphScope

    @State private var walk: MemoryGraphWalkState
    @State private var openedMemoryID: String?
    @Environment(\.dismiss) private var dismiss

    init(
        sync: PhoneContextSync,
        taskStore: RemoteTaskStore?,
        initialScope: MemoryGraphScope = .threads
    ) {
        self.sync = sync
        self.taskStore = taskStore
        self.initialScope = initialScope
        var initialWalk = MemoryGraphWalkState(scope: initialScope, window: .sevenDays)
        if let cached = sync.memoryGraph {
            initialWalk.align(with: cached)
        }
        _walk = State(initialValue: initialWalk)
    }

    var body: some View {
        MemoryOrbitGraphSurface(
            snapshot: sync.memoryGraph,
            memories: sync.memories,
            isRefreshing: sync.isRefreshingMemoryGraph,
            failure: sync.memoryGraphFailure,
            unsupported: sync.memoryGraphUnsupported,
            walk: $walk,
            showsTopBar: true,
            onBack: { dismiss() },
            onRefresh: {
                Task { await sync.refreshMemoryGraph(force: true) }
            },
            onOpenNote: { targetID in
                openedMemoryID = targetID
            }
        )
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .navigationDestination(item: $openedMemoryID) { memoryID in
            RemoteMemoryDetail(sync: sync, taskStore: taskStore, memoryID: memoryID)
        }
        .task {
            await sync.ensureMemoryGraphHydrated()
            if let snap = sync.memoryGraph {
                walk.align(with: snap)
            }
            if sync.memoryGraph == nil || (sync.memoryGraph?.version ?? 0) < 2 {
                await sync.refreshMemoryGraph(force: false)
            }
        }
        .onChange(of: sync.memoryGraph) { _, updated in
            guard let updated else { return }
            withAnimation(.spring(duration: 0.36, bounce: 0.06)) {
                walk.align(with: updated)
            }
        }
    }
}

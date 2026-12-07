import SwiftUI
import MoMoArchive

private enum PhoneTab: Hashable { case chat, today, transcripts, memory }

struct PhoneRootView: View {
    let runtime: PhoneRuntime
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab: PhoneTab = .chat
    @State private var showingSettings = false
    @State private var notebookTarget: String?
    @State private var discussionRequest: UUID?
    @State private var composerFocusToken: UInt64 = 0

    var body: some View {
        Group {
            if runtime.remoteAgent.setupStep == .welcome {
                WelcomeExperienceView(finishTitle: "开始配对", finish: { runtime.remoteAgent.advanceSetup(.connect) })
            } else if runtime.remoteAgent.setupStep == .connect {
                PhoneConnectionFlow(agent: runtime.remoteAgent, finish: { runtime.remoteAgent.advanceSetup(.completed) }, deferConnection: {
                    selectedTab = .transcripts; runtime.remoteAgent.advanceSetup(.deferred)
                })
            } else { mainTabs }
        }
        .onChange(of: runtime.remoteAgent.notifications.navigationRevision) { _, _ in
            showingSettings = false; selectedTab = .chat
        }
        .alert(
            runtime.remoteAgent.store?.activeProviderNotice?.title ?? "",
            isPresented: Binding(
                get: { runtime.remoteAgent.store?.activeProviderNotice != nil },
                set: { if !$0 { runtime.remoteAgent.store?.dismissProviderNotice() } }
            ),
            presenting: runtime.remoteAgent.store?.activeProviderNotice
        ) { notice in
            Button("知道了", role: .cancel) {
                runtime.remoteAgent.store?.dismissProviderNotice(notice.id)
            }
        } message: { notice in
            Text(verbatim: notice.message)
        }
        .onChange(of: selectedTab) { _, _ in updateChatVisibility() }
        .onChange(of: showingSettings) { _, _ in updateChatVisibility() }
        .onChange(of: scenePhase) { _, _ in updateChatVisibility() }
        .task {
            #if DEBUG
            if let initial = ProcessInfo.processInfo.environment["MOMO_UI_TEST_INITIAL_TAB"] {
                switch initial {
                case "transcripts", "timeline": selectedTab = .transcripts
                case "today", "briefing": selectedTab = .today
                case "memory", "memories": selectedTab = .memory
                default: selectedTab = .chat
                }
            }
            #endif
            if runtime.remoteAgent.notifications.route.pending != nil { selectedTab = .chat; showingSettings = false }
            updateChatVisibility()
            if scenePhase == .active { await runtime.foreground() } else { await runtime.start() }
        }
    }

    private var mainTabs: some View {
        TabView(selection: $selectedTab) {
            Tab(String(localized: "聊天"), systemImage: "bubble.left.and.bubble.right", value: .chat) {
                NavigationStack {
                    PhoneRemoteView(agent: runtime.remoteAgent, openSettings: { showingSettings = true },
                        library: runtime.library, requestWatchStatus: runtime.requestWatchStatus,
                        openLibrary: { selectedTab = .transcripts },
                        openToday: { selectedTab = .today },
                        openMemory: { id in notebookTarget = id; selectedTab = .memory },
                        dictate: runtime.remoteAgent.speechDataClient != nil ? { [weak agent = runtime.remoteAgent] samples in
                            guard let agent else { throw ChatVoiceFailure.unavailable }
                            return try await agent.dictateAudio(samples: samples)
                        } : nil,
                        stopPlayback: { await runtime.playback.stop(deactivateImmediately: true) },
                        chatIsVisible: selectedTab == .chat && !showingSettings, chatIsSelected: selectedTab == .chat,
                        composerFocusToken: composerFocusToken)
                        .recordingSourceLinks(archive: runtime.archive, playback: runtime.playback)
                }
            }
            Tab(String(localized: "今日"), systemImage: "sun.horizon", value: .today) {
                NavigationStack {
                    PhoneTodayTabHost(
                        agent: runtime.remoteAgent,
                        onOpenChat: { selectedTab = .chat },
                        onFocusComposer: {
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(80))
                                composerFocusToken &+= 1
                            }
                        },
                        onOpenMemory: { targetID in
                            if let targetID { notebookTarget = targetID }
                            selectedTab = .memory
                        }
                    )
                }
            }
            Tab(String(localized: "转录"), systemImage: "doc.text", value: .transcripts) {
                NavigationStack {
                    LibraryView(model: runtime.library, playback: runtime.playback, searchClient: runtime.remoteAgent.speechDataClient,
                        uploader: runtime.uploader,
                        delete: { try await runtime.delete(sessionID: $0) },
                        refresh: { await runtime.refresh(reconcileFiles: true, awaitRemoteSync: true) },
                        onAppearRefresh: { await runtime.refreshLibraryOnAppear() },
                        canDiscuss: runtime.remoteAgent.store != nil,
                        discuss: { discuss([$0]) }, illustrations: runtime.lifeIllustrations, openSettings: { showingSettings = true },
                        discussSources: { sources, window in discuss(sources, window: window) },
                        requestWatchStatus: runtime.requestWatchStatus,
                        onSpeakersChanged: { await runtime.didCommitTargetedSpeakerFeedback() },
                        resolveFiles: { try await runtime.resolveFiles($0, choosing: $1) })
                }
            }
            Tab(String(localized: "记忆"), systemImage: "book.closed", value: .memory) {
                NavigationStack {
                    if let sync = runtime.remoteAgent.context {
                        RemoteMemoryView(sync: sync, taskStore: runtime.remoteAgent.store, notebookTarget: $notebookTarget) { card in
                            selectedTab = .chat
                            if let store = runtime.remoteAgent.store {
                                try? store.enqueueIndependentMessage(card.prompt)
                                runtime.remoteAgent.connectionManager.wakeIfBackedOff()
                                Task { await store.refresh(userInitiated: true) }
                            }
                        }
                        .recordingSourceLinks(archive: runtime.archive, playback: runtime.playback)
                    } else {
                        ContentUnavailableView {
                            Label("尚未连接 Mac", systemImage: "book.closed")
                        } description: {
                            Text("配对并连接 Mac 后，即可在这里查看和管理长期记忆。")
                        } actions: {
                            Button("连接 Mac") {
                                runtime.remoteAgent.advanceSetup(.connect)
                            }
                            .buttonStyle(ClientPrimaryButton())
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .phonePageSurface()
                        .navigationTitle("记忆")
                        .navigationBarTitleDisplayMode(.inline)
                    }
                }
            }
        }
        .tint(MoMoPalette.ink)
        .phonePageSurface()
        .environment(runtime.earphone)
        .environment(runtime.remoteAgent)
        .environment(runtime.uploader)
        .sheet(isPresented: $showingSettings) {
            NavigationStack {
                SettingsView(archive: runtime.archive, remoteAgent: runtime.remoteAgent,
                    uploader: runtime.uploader,
                    speechSettings: runtime.speechSettings, illustrations: runtime.lifeIllustrations, earphone: runtime.earphone,
                    onSpeakersChanged: { await runtime.didMutateSpeakers() })
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showingSettings = false } } }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let failure = runtime.failure ?? runtime.refreshFailure ?? runtime.syncFailure ?? runtime.statusFailure ?? runtime.library.speakerFeedbackFailure {
                HStack {
                    Text(failure).font(.footnote).accessibilityIdentifier("app.failure")
                    Button("关闭", action: runtime.dismissFailure).accessibilityIdentifier("app.failure.dismiss")
                }.padding(12).background(.regularMaterial)
            }
        }
        .overlay(alignment: .top) {
            if selectedTab != .chat {
                PhoneTabConnectingOverlay(agent: runtime.remoteAgent)
            }
        }
    }

    private func updateChatVisibility() {
        runtime.remoteAgent.notifications.chatVisible = selectedTab == .chat && !showingSettings && scenePhase == .active
    }

    private func discuss(_ sources: [SourceReference], window: TimelineWindow? = nil) {
        let request = UUID()
        discussionRequest = request
        selectedTab = .chat
        Task {
            let resolved = await runtime.prepareSourcesForDiscussion(sources)
            guard discussionRequest == request, selectedTab == .chat else { return }
            let title: String
            if let window {
                let start = TimelineDate.time(window.id.start, offset: window.id.timezoneOffset)
                let end = TimelineDate.time(window.end, offset: window.id.timezoneOffset)
                title = String(localized: "录音 · \(start)–\(end)")
            } else {
                title = String(localized: "录音引用")
            }
            runtime.remoteAgent.selectSources(resolved, title: title)
        }
    }
}

/// Leaf host isolating `context.memories` observations from `PhoneRootView`'s 4-tab hierarchy.
private struct PhoneTodayTabHost: View {
    let agent: PhoneRemoteAgent
    let onOpenChat: () -> Void
    let onFocusComposer: () -> Void
    let onOpenMemory: (String?) -> Void

    var body: some View {
        if agent.connection != nil {
            let memories = agent.context?.memories ?? []
            TodayMagazineView(
                store: agent.interestReading,
                fallbackBriefing: DreamBriefingDocument.resolve(from: memories),
                canDispatchAction: agent.store != nil,
                onSelectActionCard: { card in
                    onOpenChat()
                    if let store = agent.store {
                        try? store.enqueueIndependentMessage(card.prompt)
                        agent.connectionManager.wakeIfBackedOff()
                        Task { await store.refresh(userInitiated: true) }
                    }
                },
                onDispatchTodo: { todo in
                    if let store = agent.store {
                        store.setDraft(TodayTodoPromptBuilder.draft(for: todo))
                    }
                    onOpenChat()
                    onFocusComposer()
                },
                onOpenMemoryURL: { url in
                    if let matched = DreamMemoryLinkResolver.resolve(url: url, in: memories) {
                        onOpenMemory(matched.id)
                    } else {
                        Task {
                            await agent.context?.refreshMemories()
                            let matchedID = DreamMemoryLinkResolver.resolve(url: url, in: agent.context?.memories ?? [])?.id
                            onOpenMemory(matchedID)
                        }
                    }
                },
                onRefreshRequested: {
                    await agent.context?.refreshMemories()
                }
            )
        } else {
            ContentUnavailableView {
                Label("尚未连接 Mac", systemImage: "sun.horizon")
            } description: {
                Text("配对并连接 Mac 后，即可在这里阅读每日简报与延伸发现。")
            } actions: {
                Button("连接 Mac") {
                    agent.advanceSetup(.connect)
                }
                .buttonStyle(ClientPrimaryButton())
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .phonePageSurface()
            .navigationTitle("今日")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// Leaf overlay isolating `connectionManager.state` transitions from `PhoneRootView`'s 4-tab hierarchy.
private struct PhoneTabConnectingOverlay: View {
    let agent: PhoneRemoteAgent
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if agent.connection != nil,
           agent.connectionManager.state == .checking,
           !agent.connectionManager.isProbingLiveSession {
            connectingPill
                .padding(.top, 8)
                .allowsHitTesting(false)
                .accessibilityIdentifier("remote.connectingBanner")
        }
    }

    @ViewBuilder private var connectingPill: some View {
        let label = HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text("正在连接中")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        if reduceTransparency {
            label
                .background(MoMoPalette.paper, in: Capsule())
                .overlay { Capsule().strokeBorder(MoMoPalette.line, lineWidth: 0.5) }
        } else if #available(iOS 26, *) {
            label.glassEffect(.regular, in: .capsule)
        } else {
            label.background(.regularMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(MoMoPalette.line, lineWidth: 0.5) }
        }
    }
}

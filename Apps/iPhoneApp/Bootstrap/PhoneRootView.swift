import SwiftUI
import UIKit
import MoMoAgentClient
import MoMoArchive

enum PhoneTab: Hashable { case chat, today, transcripts }

struct PhoneRootView: View {
    let runtime: PhoneRuntime
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var profileTransitionNamespace
    @State private var selectedTab: PhoneTab = .chat
    @State private var showingDrawer = false
    @State private var showingSpace = false
    @State private var spaceInitialSegment: SpaceContentSegment = .files
    @State private var spaceInitialSearchQuery = ""
    @State private var showingConnectors = false
    @State private var showingSettings = false
    @State private var showingProfile = false
    @State private var profileInitialDestination: MoMoProfileDestination? = nil
    @State private var profileUsesZoomTransition = false
    @State private var notebookTarget: String?
    @State private var pendingTranscriptSource: SourceReference?
    @State private var pendingRemoteTranscriptHit: RecordingSearchMatch?
    @State private var discussionRequest: UUID?
    @State private var composerFocusToken: UInt64 = 0
    @State private var todoFocusTask: Task<Void, Never>?
    @State private var drawerFollowUpTask: Task<Void, Never>?

    private var hasModalOverlay: Bool {
        showingSettings || showingProfile || showingSpace || showingConnectors
    }

    private var isChatSurfaceVisible: Bool {
        selectedTab == .chat && !showingDrawer && !hasModalOverlay
    }

    var body: some View {
        Group {
            if runtime.remoteAgent.isOnboardingIncomplete {
                PhoneConnectionFlow(
                    agent: runtime.remoteAgent,
                    earphone: runtime.earphone,
                    mode: .onboarding,
                    finish: {
                        dismissAllOverlays()
                        selectedTab = .chat
                        runtime.remoteAgent.advanceSetup(.completed)
                    }
                )
            } else { mainTabs }
        }
        .environment(runtime.earphone)
        .onChange(of: runtime.remoteAgent.notifications.navigationRevision) { _, _ in
            dismissAllOverlays()
            selectedTab = .chat
        }
        .background {
            PhoneProviderNoticeHost(agent: runtime.remoteAgent)
        }
        .onChange(of: isChatSurfaceVisible) { _, visible in
            if !visible {
                todoFocusTask?.cancel()
                todoFocusTask = nil
            }
            runtime.setActiveTabIsChat(visible)
            updateChatVisibility()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                todoFocusTask?.cancel()
                todoFocusTask = nil
            }
            updateChatVisibility()
        }
        .task(id: selectedTab == .today) {
            guard selectedTab == .today,
                  runtime.remoteAgent.connection != nil,
                  runtime.remoteAgent.connectionManager.state == .ready else { return }
            await runtime.remoteAgent.interestReading.refresh(minimumInterval: 30)
        }
        .task {
            #if DEBUG
            if let initial = ProcessInfo.processInfo.environment["MOMO_UI_TEST_INITIAL_TAB"] {
                switch initial {
                case "transcripts", "timeline": selectedTab = .transcripts
                case "today", "briefing": selectedTab = .today
                case "space":
                    selectedTab = .chat
                    showingSpace = true
                case "connectors":
                    selectedTab = .chat
                    showingConnectors = true
                case "memory", "memories":
                    selectedTab = .chat
                    profileInitialDestination = .memory
                    showingProfile = true
                default: selectedTab = .chat
                }
            }
            #endif
            if runtime.remoteAgent.notifications.route.pending != nil {
                dismissAllOverlays()
                selectedTab = .chat
            }
            runtime.setActiveTabIsChat(isChatSurfaceVisible)
            updateChatVisibility()
            if scenePhase == .active { await runtime.foreground() } else { await runtime.start() }
        }
    }

    private func setDrawerOpen(_ open: Bool) {
        drawerFollowUpTask?.cancel()
        drawerFollowUpTask = nil
        if reduceMotion {
            showingDrawer = open
        } else {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.90)) {
                showingDrawer = open
            }
        }
    }

    private func closeDrawerAndPresent(_ present: @escaping @MainActor () -> Void) {
        guard showingDrawer else {
            drawerFollowUpTask?.cancel()
            drawerFollowUpTask = nil
            present()
            return
        }
        setDrawerOpen(false)
        if reduceMotion {
            present()
            return
        }
        drawerFollowUpTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            drawerFollowUpTask = nil
            present()
        }
    }

    private func dismissAllOverlays() {
        drawerFollowUpTask?.cancel()
        drawerFollowUpTask = nil
        showingDrawer = false
        showingSpace = false
        spaceInitialSegment = .files
        spaceInitialSearchQuery = ""
        showingConnectors = false
        showingSettings = false
        showingProfile = false
        profileInitialDestination = nil
        profileUsesZoomTransition = false
        notebookTarget = nil
    }

    private func openSpaceModal(segment: SpaceContentSegment? = nil, searchQuery: String = "") {
        closeDrawerAndPresent {
            spaceInitialSegment = segment ?? .files
            spaceInitialSearchQuery = searchQuery
            showingSpace = true
        }
    }

    private func openMoMoProfile(destination: MoMoProfileDestination? = nil, notebookTarget targetID: String? = nil) {
        closeDrawerAndPresent {
            notebookTarget = targetID
            profileInitialDestination = destination
            profileUsesZoomTransition = (selectedTab == .chat && destination == nil && !reduceMotion)
            if let memories = runtime.remoteAgent.context?.memories, !memories.isEmpty {
                runtime.remoteAgent.prewarmMemoryProjection(memories: memories)
            }
            showingProfile = true
        }
    }

    private func closeMoMoProfile() {
        showingProfile = false
    }

    private func focusComposerSoon() {
        todoFocusTask?.cancel()
        todoFocusTask = Task { @MainActor in
            // Let the iOS TabView transition and multi-line composer height commit
            // settle before requesting first responder so UIKeyboardTaskQueue never
            // races an in-flight tab / safeAreaInset relayout.
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled, isChatSurfaceVisible, scenePhase == .active else { return }
            composerFocusToken &+= 1
        }
    }

    private var mainTabs: some View {
        PhoneNavigationDrawerContainer(
            isOpen: $showingDrawer,
            isEdgeGestureEnabled: !hasModalOverlay
        ) { _ in
            PhoneNavigationDrawerPanel(
                runtime: runtime,
                selectedTab: $selectedTab,
                onSelectTab: { tab in
                    selectedTab = tab
                    setDrawerOpen(false)
                },
                onOpenSpace: { segment, query in
                    openSpaceModal(segment: segment, searchQuery: query)
                },
                onOpenConnectors: {
                    closeDrawerAndPresent { showingConnectors = true }
                },
                onOpenSettings: {
                    closeDrawerAndPresent { showingSettings = true }
                },
                onJumpToChatMessage: { msgID in
                    setDrawerOpen(false)
                    selectedTab = .chat
                    runtime.remoteAgent.store?.requestMessageFocus(msgID)
                },
                onOpenMemory: { memoryID in
                    openMoMoProfile(destination: .memory, notebookTarget: memoryID)
                },
                onOpenLocalTranscript: { source in
                    setDrawerOpen(false)
                    selectedTab = .transcripts
                    pendingTranscriptSource = source
                },
                onOpenRemoteTranscript: { hit in
                    setDrawerOpen(false)
                    selectedTab = .transcripts
                    pendingRemoteTranscriptHit = hit
                }
            )
        } content: {
            tabViewContent
                .tint(MoMoPalette.ink)
                .phonePageSurface()
                .safeAreaInset(edge: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        PhoneRuntimeFailureBanner(runtime: runtime)
                        PhoneCaptureSwitchNoticeBanner(earphone: runtime.earphone, suppressed: showingSettings)
                        PhoneUpdateBanner(updater: runtime.updater)
                    }
                }
                .overlay {
                    PhoneTabBarEdgeTouchOverlay(
                        tabs: [.chat, .today, .transcripts],
                        selectedTab: $selectedTab,
                        isEnabled: !showingDrawer && !hasModalOverlay
                    )
                    .ignoresSafeArea()
                }
        }
        .environment(runtime.remoteAgent)
        .environment(runtime.uploader)
        .fullScreenCover(isPresented: $showingProfile, onDismiss: {
            profileInitialDestination = nil
            profileUsesZoomTransition = false
            notebookTarget = nil
        }) {
            let profileView = MoMoProfileHomeView(
                spaceStore: runtime.remoteAgent.space,
                taskStore: runtime.remoteAgent.store,
                isOnline: runtime.remoteAgent.connectionManager.state == .ready,
                fallbackMemoryCount: runtime.remoteAgent.context?.memories.count ?? 0,
                initialDestination: profileInitialDestination,
                onDismiss: { closeMoMoProfile() },
                onTalkToAdjustPreferences: {
                    if let store = runtime.remoteAgent.store {
                        store.setDraft(String(localized: "帮我微调一下咱俩的相处偏好："))
                    }
                    selectedTab = .chat
                    focusComposerSoon()
                }
            ) {
                PhoneMemoryTabHost(
                    runtime: runtime,
                    notebookTarget: $notebookTarget,
                    onOpenChat: {
                        closeMoMoProfile()
                        selectedTab = .chat
                    },
                    onConnectMac: {
                        dismissAllOverlays()
                        runtime.remoteAgent.advanceSetup(.connect)
                    }
                )
            }
            .environment(runtime.remoteAgent)
            .environment(runtime.uploader)

            if profileUsesZoomTransition && !reduceMotion {
                profileView
                    .navigationTransition(.zoom(sourceID: "momo.profile.avatar", in: profileTransitionNamespace))
            } else {
                profileView
            }
        }
        .fullScreenCover(isPresented: $showingSpace, onDismiss: {
            spaceInitialSegment = .files
            spaceInitialSearchQuery = ""
        }) {
            NavigationStack {
                PhoneSpaceTabHost(
                    runtime: runtime,
                    isTabSelected: showingSpace,
                    initialSegment: spaceInitialSegment,
                    initialSearchQuery: spaceInitialSearchQuery,
                    onAskMoMo: { item in
                        showingSpace = false
                        if let store = runtime.remoteAgent.store {
                            store.setDraft(String(localized: "结合「\(item.title)」，帮我继续细化一下："))
                        }
                        selectedTab = .chat
                        focusComposerSoon()
                    },
                    onJumpToMessage: { msgID in
                        showingSpace = false
                        selectedTab = .chat
                        runtime.remoteAgent.store?.requestMessageFocus(msgID)
                    },
                    onConnectMac: {
                        dismissAllOverlays()
                        runtime.remoteAgent.advanceSetup(.connect)
                    }
                )
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            showingSpace = false
                        } label: {
                            Image(systemName: "chevron.backward")
                                .font(.system(size: 16, weight: .semibold))
                        }
                        .accessibilityLabel("返回")
                        .accessibilityIdentifier("space.close")
                    }
                }
            }
            .tint(MoMoPalette.ink)
            .environment(runtime.remoteAgent)
            .environment(runtime.uploader)
        }
        .sheet(isPresented: $showingConnectors) {
            NavigationStack {
                PhoneConnectorsView(remoteAgent: runtime.remoteAgent)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { showingConnectors = false }
                        }
                    }
            }
            .tint(MoMoPalette.ink)
            .environment(runtime.remoteAgent)
        }
        .sheet(isPresented: $showingSettings) {
            NavigationStack {
                SettingsView(archive: runtime.archive, remoteAgent: runtime.remoteAgent,
                    uploader: runtime.uploader,
                    speechSettings: runtime.speechSettings, illustrations: runtime.lifeIllustrations, earphone: runtime.earphone,
                    updater: runtime.updater,
                    onSpeakersChanged: { await runtime.didMutateSpeakers() },
                    onBeforePreviewPlayback: { await runtime.playback.stop(deactivateImmediately: true) })
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showingSettings = false } } }
            }
        }
    }

    private var tabViewContent: some View {
        TabView(selection: $selectedTab) {
            Tab(String(localized: "聊天"), systemImage: "bubble.left.and.bubble.right", value: .chat) {
                // Mount PhoneRemoteView directly without an empty NavigationStack wrapper so the
                // chat composer responder chain stays flat and ChatKeyboardDockedViewController's
                // explicit composerBottomConstraint coordinates directly with UITabBarController.
                PhoneRemoteView(agent: runtime.remoteAgent, openDrawer: { setDrawerOpen(true) },
                    updater: runtime.updater,
                    library: runtime.library, requestWatchStatus: runtime.requestWatchStatus(viewing:),
                    openLibrary: { selectedTab = .transcripts },
                    openToday: { selectedTab = .today },
                    openMemory: { id in
                        openMoMoProfile(destination: .memory, notebookTarget: id)
                    },
                    openSpace: { openSpaceModal() },
                    openProfile: { openMoMoProfile(destination: nil) },
                    profileTransitionNamespace: profileTransitionNamespace,
                    canDictate: { [weak agent = runtime.remoteAgent] in agent?.backendDataClient != nil },
                    dictate: { [weak agent = runtime.remoteAgent] samples in
                        guard let agent else { throw ChatVoiceFailure.unavailable }
                        return try await agent.dictateAudio(samples: samples)
                    },
                    stopPlayback: { await runtime.playback.stop(deactivateImmediately: true) },
                    chatIsVisible: isChatSurfaceVisible, chatIsSelected: selectedTab == .chat,
                    composerFocusToken: composerFocusToken)
                    .recordingSourceLinks(archive: runtime.archive, playback: runtime.playback)
            }
            Tab(String(localized: "今日"), systemImage: "sun.horizon", value: .today) {
                NavigationStack {
                    PhoneTodayTabHost(
                        agent: runtime.remoteAgent,
                        isTabSelected: selectedTab == .today,
                        onOpenDrawer: { setDrawerOpen(true) },
                        onOpenChat: { selectedTab = .chat },
                        onFocusComposer: { focusComposerSoon() },
                        onOpenMemory: { targetID in
                            openMoMoProfile(destination: .memory, notebookTarget: targetID)
                        }
                    )
                }
            }
            Tab(String(localized: "转录"), systemImage: "doc.text", value: .transcripts) {
                NavigationStack {
                    PhoneTranscriptsTabHost(
                        runtime: runtime,
                        isTabSelected: selectedTab == .transcripts,
                        pendingSourceTarget: $pendingTranscriptSource,
                        pendingRemoteHit: $pendingRemoteTranscriptHit,
                        discuss: { discuss([$0]) },
                        discussSources: { sources, window in discuss(sources, window: window) }
                    )
                }
            }
        }
    }

    private func updateChatVisibility() {
        runtime.remoteAgent.notifications.chatVisible = isChatSurfaceVisible && scenePhase == .active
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
            let libraryID = await runtime.discussionLibraryID(for: resolved)
            runtime.remoteAgent.selectSources(resolved, title: title, libraryID: libraryID)
        }
    }
}

/// Leaf banner isolating runtime/Watch/library failure strings from `PhoneRootView`'s 3-tab hierarchy
/// so transient status/sync clears never re-evaluate Chat or disrupt the composer's Paste edit menu.
private struct PhoneRuntimeFailureBanner: View {
    let runtime: PhoneRuntime

    var body: some View {
        if let failure = runtime.failure ?? runtime.refreshFailure ?? runtime.syncFailure ?? runtime.statusFailure ?? runtime.library.speakerFeedbackFailure {
            HStack {
                Text(failure).font(.footnote).accessibilityIdentifier("app.failure")
                Button("关闭", action: runtime.dismissFailure).accessibilityIdentifier("app.failure.dismiss")
            }.padding(12).background(.regularMaterial)
        }
    }
}

/// Leaf banner isolating capture-device switch notices (including Watch-takeover mutual exclusion)
/// from `PhoneRootView`'s 3-tab hierarchy. Suppressed while Settings is open since `CaptureDeviceSettingsView`
/// displays the inline card directly.
private struct PhoneCaptureSwitchNoticeBanner: View {
    let earphone: EarphoneCaptureRuntime?
    let suppressed: Bool

    var body: some View {
        if !suppressed, let earphone, let notice = earphone.switchNotice {
            CaptureSwitchNoticeView(
                notice: notice,
                style: .bar,
                identifier: "app.captureSwitchNotice",
                dismissIdentifier: "app.captureSwitchNotice.dismiss",
                onDismiss: { earphone.dismissSwitchNotice() }
            )
        }
    }
}

/// Zero-size leaf isolating `store.activeProviderNotice` alerts from `PhoneRootView`'s 3-tab hierarchy.
private struct PhoneProviderNoticeHost: View {
    let agent: PhoneRemoteAgent

    var body: some View {
        Color.clear
            .alert(
                agent.store?.activeProviderNotice?.title ?? "",
                isPresented: Binding(
                    get: { agent.store?.activeProviderNotice != nil },
                    set: { if !$0 { agent.store?.dismissProviderNotice() } }
                ),
                presenting: agent.store?.activeProviderNotice
            ) { notice in
                Button("知道了", role: .cancel) {
                    agent.store?.dismissProviderNotice(notice.id)
                }
            } message: { notice in
                Text(verbatim: notice.message)
            }
    }
}

/// Leaf host isolating `backendDataClient` and `store` observations on the Transcripts tab from `PhoneRootView`.
private struct PhoneTranscriptsTabHost: View {
    let runtime: PhoneRuntime
    let isTabSelected: Bool
    @Binding var pendingSourceTarget: SourceReference?
    @Binding var pendingRemoteHit: RecordingSearchMatch?
    let discuss: (SourceReference) -> Void
    let discussSources: ([SourceReference], TimelineWindow) -> Void

    private var isMacDisconnected: Bool {
        guard runtime.remoteAgent.store != nil else { return false }
        let conn = runtime.remoteAgent.connectionManager
        if conn.isSilentRecovering { return false }
        switch conn.state {
        case .unavailable, .waitingForNetwork, .authenticationRequired, .retrying:
            return true
        case .idle, .checking, .ready:
            if let probe = runtime.remoteAgent.speechStatus, case .failed = probe.state {
                return true
            }
            return false
        }
    }

    var body: some View {
        LibraryView(
            model: runtime.library,
            playback: runtime.playback,
            searchClient: runtime.remoteAgent.backendDataClient,
            uploader: runtime.uploader,
            delete: { try await runtime.delete(sessionID: $0) },
            refresh: { await runtime.refresh(reconcileFiles: true, awaitRemoteSync: true) },
            onAppearRefresh: { await runtime.refreshLibraryOnAppear() },
            canDiscuss: runtime.remoteAgent.store != nil,
            isMacDisconnected: isMacDisconnected,
            discuss: discuss,
            illustrations: runtime.lifeIllustrations,
            dayContext: runtime.dayContext,
            discussSources: discussSources,
            requestWatchStatus: runtime.requestWatchStatus(viewing:),
            onSpeakersChanged: { await runtime.didCommitTargetedSpeakerFeedback() },
            resolveFiles: { try await runtime.resolveFiles($0, choosing: $1) },
            isTabSelected: isTabSelected,
            externalSourceTarget: $pendingSourceTarget,
            externalRemoteHit: $pendingRemoteHit
        )
    }
}

/// Leaf host isolating `remoteAgent.space` observations on the Space destination from `PhoneRootView`.
private struct PhoneSpaceTabHost: View {
    let runtime: PhoneRuntime
    let isTabSelected: Bool
    var initialSegment: SpaceContentSegment = .files
    var initialSearchQuery: String = ""
    let onAskMoMo: (SpaceItem) -> Void
    let onJumpToMessage: (String) -> Void
    let onConnectMac: () -> Void

    var body: some View {
        if runtime.remoteAgent.connection != nil {
            SpaceGalleryView(
                spaceStore: runtime.remoteAgent.space,
                taskStore: runtime.remoteAgent.store,
                isTabSelected: isTabSelected,
                initialSegment: initialSegment,
                initialSearchQuery: initialSearchQuery,
                allowsAutoRefresh: { [weak agent = runtime.remoteAgent] in
                    agent?.connectionManager.state == .ready
                },
                onAskMoMo: onAskMoMo,
                onJumpToMessage: onJumpToMessage
            )
        } else {
            PhoneUnconnectedMacPlaceholder(
                navigationTitle: "资源库",
                systemImage: "rectangle.stack",
                description: "配对并连接 Mac 后，对话里的网页、文档、图片和视频会自动收纳在这里。"
            ) {
                onConnectMac()
            }
        }
    }
}

/// Leaf host isolating `remoteAgent.context` and `remoteAgent.store` observations on the Memory destination from `PhoneRootView`.
private struct PhoneMemoryTabHost: View {
    let runtime: PhoneRuntime
    @Binding var notebookTarget: String?
    let onOpenChat: () -> Void
    let onConnectMac: () -> Void

    var body: some View {
        if let sync = runtime.remoteAgent.context {
            RemoteMemoryView(
                sync: sync,
                taskStore: runtime.remoteAgent.store,
                projection: runtime.remoteAgent.memoryProjection,
                learnedPreferencesRefreshToken: runtime.remoteAgent.learnedPreferencesRefreshToken,
                notebookTarget: $notebookTarget,
                allowsAutoRefresh: { [weak agent = runtime.remoteAgent] in
                    agent?.connectionManager.state == .ready
                }
            ) { card in
                onOpenChat()
                if let store = runtime.remoteAgent.store {
                    try? store.enqueueIndependentMessage(card.prompt)
                    runtime.remoteAgent.connectionManager.wakeIfBackedOff()
                    Task { await store.refresh(userInitiated: true) }
                }
            }
            .recordingSourceLinks(archive: runtime.archive, playback: runtime.playback)
        } else {
            PhoneUnconnectedMacPlaceholder(
                navigationTitle: "记忆",
                systemImage: "book.closed",
                description: "配对并连接 Mac 后，即可在这里查看和管理长期记忆。"
            ) {
                onConnectMac()
            }
        }
    }
}

/// Leaf host isolating `context.memories` observations from `PhoneRootView`'s 3-tab hierarchy.
private struct PhoneTodayTabHost: View {
    let agent: PhoneRemoteAgent
    let isTabSelected: Bool
    let onOpenDrawer: () -> Void
    let onOpenChat: () -> Void
    let onFocusComposer: () -> Void
    let onOpenMemory: (String?) -> Void

    var body: some View {
        if agent.connection != nil {
            TodayMagazineView(
                store: agent.interestReading,
                fallbackBriefing: agent.context?.cachedFallbackBriefing,
                canDispatchAction: agent.store != nil,
                isTabSelected: isTabSelected,
                allowsAutoRefresh: { [weak agent] in
                    agent?.connectionManager.state == .ready
                },
                onOpenDrawer: onOpenDrawer,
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
                    if let matched = DreamMemoryLinkResolver.resolve(url: url, in: agent.context?.memories ?? []) {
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
            PhoneUnconnectedMacPlaceholder(
                navigationTitle: "今日",
                systemImage: "sun.horizon",
                description: "配对并连接 Mac 后，即可在这里阅读每日简报与延伸发现。"
            ) {
                agent.advanceSetup(.connect)
            }
        }
    }
}

private struct PhoneUnconnectedMacPlaceholder: View {
    let navigationTitle: LocalizedStringKey
    let systemImage: String
    let description: LocalizedStringKey
    let onConnect: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("尚未连接 Mac", systemImage: systemImage)
        } description: {
            Text(description)
        } actions: {
            Button("连接 Mac", action: onConnect)
                .buttonStyle(ClientPrimaryButton(fillsWidth: false))
                .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .phonePageSurface()
        .navigationTitle(navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Captures taps in the outer bottom/side margins around iOS 26+'s floating capsule `UITabBar`
/// so taps under or beside a tab item switch tabs instead of falling through to underlying
/// scroll views (e.g. `TodayMagazineView`). Native `UIControl` tab buttons are never intercepted.
private struct PhoneTabBarEdgeTouchOverlay: UIViewRepresentable {
    let tabs: [PhoneTab]
    @Binding var selectedTab: PhoneTab
    let isEnabled: Bool

    func makeUIView(context: Context) -> PhoneTabBarEdgeTouchView {
        PhoneTabBarEdgeTouchView()
    }

    func updateUIView(_ view: PhoneTabBarEdgeTouchView, context: Context) {
        view.tabs = tabs
        view.isTouchForwardingEnabled = isEnabled
        view.onSelectTab = { tab in
            if selectedTab != tab {
                selectedTab = tab
            }
        }
    }
}

@MainActor
private final class PhoneTabBarEdgeTouchView: UIView {
    var tabs: [PhoneTab] = []
    var isTouchForwardingEnabled = true
    var onSelectTab: ((PhoneTab) -> Void)?

    private weak var cachedTabBar: UITabBar?
    private var pendingStartPoint: CGPoint?
    private var isKeyboardVisible = false
    nonisolated(unsafe) private var keyboardObservers: [NSObjectProtocol] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        configureOverlay()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureOverlay()
    }

    deinit {
        let center = NotificationCenter.default
        for observer in keyboardObservers {
            center.removeObserver(observer)
        }
    }

    private func configureOverlay() {
        backgroundColor = .clear
        isOpaque = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        let center = NotificationCenter.default
        let willShow = center.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] note in
            let endFrame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            MainActor.assumeIsolated { self?.handleKeyboardEndFrame(endFrame) }
        }
        let willChange = center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] note in
            let endFrame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            MainActor.assumeIsolated { self?.handleKeyboardEndFrame(endFrame) }
        }
        let willHide = center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.isKeyboardVisible = false }
        }
        let didHide = center.addObserver(forName: UIResponder.keyboardDidHideNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.isKeyboardVisible = false }
        }
        keyboardObservers = [willShow, willChange, willHide, didHide]
    }

    private func handleKeyboardEndFrame(_ endFrame: CGRect?) {
        guard let window, let endFrame else {
            isKeyboardVisible = false
            return
        }
        let localFrame = window.convert(endFrame, from: nil)
        let overlap = window.bounds.maxY - localFrame.minY
        isKeyboardVisible = overlap > 10 && localFrame.height > 10
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isTouchForwardingEnabled, !isKeyboardVisible, !isHidden, alpha > 0.01, !tabs.isEmpty, let window,
              let tabBar = resolveTabBar(in: window),
              !tabBar.isHidden, tabBar.alpha > 0.01, tabBar.window === window else {
            return nil
        }
        let barFrame = tabBar.convert(tabBar.bounds, to: self)
        guard barFrame.width > 100, barFrame.height > 20,
              barFrame.maxY <= bounds.maxY + 2,
              barFrame.minY >= bounds.maxY - 140,
              barFrame.minY < bounds.maxY - 12 else {
            return nil
        }
        let barBand = CGRect(x: 0, y: barFrame.minY, width: bounds.width, height: bounds.maxY - barFrame.minY)
        guard barBand.contains(point) else { return nil }
        guard !Self.hasActiveTextInputFirstResponder(in: window),
              !hasPresentedModal(in: window, tabBar: tabBar) else {
            return nil
        }

        let pointInBar = tabBar.convert(point, from: self)
        if let nativeHit = tabBar.hitTest(pointInBar, with: event),
           Self.containsInteractiveControl(nativeHit, stoppingAt: tabBar) {
            return nil
        }
        return self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard touches.count == 1, let touch = touches.first else {
            pendingStartPoint = nil
            return
        }
        pendingStartPoint = touch.location(in: self)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let start = pendingStartPoint, let touch = touches.first else { return }
        let loc = touch.location(in: self)
        if hypot(loc.x - start.x, loc.y - start.y) > 16 {
            pendingStartPoint = nil
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        pendingStartPoint = nil
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let start = pendingStartPoint, let touch = touches.first, !tabs.isEmpty else {
            pendingStartPoint = nil
            return
        }
        pendingStartPoint = nil
        let end = touch.location(in: self)
        guard hypot(end.x - start.x, end.y - start.y) <= 16,
              let window, let tabBar = resolveTabBar(in: window) else {
            return
        }
        let barFrame = tabBar.convert(tabBar.bounds, to: self)
        guard end.y >= barFrame.minY - 8, end.y <= bounds.maxY + 2,
              let targetTab = resolveTab(atX: end.x, in: tabBar) else {
            return
        }
        onSelectTab?(targetTab)
    }

    private func resolveTab(atX x: CGFloat, in tabBar: UITabBar) -> PhoneTab? {
        guard !tabs.isEmpty else { return nil }
        let controls = Self.tabControls(in: tabBar, relativeTo: self)
        if controls.count == tabs.count {
            var bestIndex = 0
            var bestDistance = CGFloat.greatestFiniteMagnitude
            for (idx, frame) in controls.enumerated() {
                let distance = abs(frame.midX - x)
                if distance < bestDistance {
                    bestDistance = distance
                    bestIndex = idx
                }
            }
            return tabs[bestIndex]
        }
        let clampedX = max(0, min(max(1, bounds.width) - 0.5, x))
        let index = Int(floor((clampedX / max(1, bounds.width)) * CGFloat(tabs.count)))
        return tabs[min(max(0, index), tabs.count - 1)]
    }

    private func resolveTabBar(in window: UIWindow) -> UITabBar? {
        if let cached = cachedTabBar, cached.window === window, !cached.isHidden {
            return cached
        }
        let rootView = window.rootViewController?.view ?? window
        let found = Self.findTabBar(in: rootView, ignoring: self)
        cachedTabBar = found
        return found
    }

    private func hasPresentedModal(in window: UIWindow, tabBar: UITabBar) -> Bool {
        func hasModal(in controller: UIViewController?) -> Bool {
            guard let controller else { return false }
            if controller.presentedViewController != nil { return true }
            return controller.children.contains(where: hasModal(in:))
        }
        if hasModal(in: window.rootViewController) {
            return true
        }
        var responder: UIResponder? = tabBar
        while let next = responder?.next {
            if let vc = next as? UIViewController {
                return hasModal(in: vc)
            }
            responder = next
        }
        return false
    }

    private static func hasActiveTextInputFirstResponder(in root: UIView) -> Bool {
        if (root is UITextView || root is UITextField), root.isFirstResponder {
            return true
        }
        for sub in root.subviews where hasActiveTextInputFirstResponder(in: sub) {
            return true
        }
        return false
    }

    private static func containsInteractiveControl(_ view: UIView, stoppingAt ancestor: UIView) -> Bool {
        var cur: UIView? = view
        while let candidate = cur {
            if candidate is UIControl {
                return true
            }
            if candidate === ancestor {
                break
            }
            cur = candidate.superview
        }
        return false
    }

    private static func findTabBar(in root: UIView, ignoring ignored: UIView) -> UITabBar? {
        if root === ignored { return nil }
        if let tabBar = root as? UITabBar, !tabBar.isHidden {
            return tabBar
        }
        for subview in root.subviews {
            if let found = findTabBar(in: subview, ignoring: ignored) {
                return found
            }
        }
        return nil
    }

    private static func tabControls(in tabBar: UITabBar, relativeTo target: UIView) -> [CGRect] {
        var frames: [CGRect] = []
        func collect(_ view: UIView) {
            if let control = view as? UIControl, control.isUserInteractionEnabled, !control.isHidden, control.alpha > 0.01 {
                let rect = control.convert(control.bounds, to: target)
                if rect.width > 12, rect.height > 12 {
                    frames.append(rect)
                    return
                }
            }
            for sub in view.subviews {
                collect(sub)
            }
        }
        collect(tabBar)
        frames.sort { $0.minX < $1.minX }
        // Deduplicate mirrored portal/glass copies that occupy the exact same horizontal slot.
        var merged: [CGRect] = []
        for frame in frames {
            if let last = merged.last, abs(last.midX - frame.midX) < 12 {
                continue
            }
            merged.append(frame)
        }
        return merged
    }
}

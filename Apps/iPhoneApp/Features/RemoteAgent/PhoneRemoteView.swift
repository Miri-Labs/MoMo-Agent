import SwiftUI
import UIKit
import MoMoAgentClient
import MoMoArchive

struct PhoneRemoteView: View {
    let agent: PhoneRemoteAgent
    let openDrawer: () -> Void
    var updater: PhoneUpdater? = nil
    var library: LibraryModel? = nil
    var watchStatus: WatchStatusObservation? = nil
    var requestWatchStatus: ((Bool) -> Void)?
    let openLibrary: () -> Void
    var openToday: () -> Void = {}
    var openMemory: (String?) -> Void = { _ in }
    var openSpace: () -> Void = {}
    var openProfile: () -> Void = {}
    var profileTransitionNamespace: Namespace.ID? = nil
    var canDictate: (() -> Bool)? = nil
    var dictate: (@Sendable ([Float]) async throws -> String)? = nil
    var stopPlayback: () async -> Void = {}
    var chatIsVisible = true
    var chatIsSelected = true
    var composerFocusToken: UInt64 = 0
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var showingTasks = false
    @State private var tasksSheetDetent: PresentationDetent = .medium
    @State private var showingDesktop = false
    @State private var reconnecting = false
    @State private var pendingPrefillPrompt: String?
    @State private var pendingJumpMessageID: String?

    var body: some View {
        Group {
            if let store = agent.store {
                RemoteConversationView(store: store, agent: agent, library: library, watchStatus: watchStatus,
                    requestWatchStatus: requestWatchStatus, openLibrary: openLibrary, openToday: openToday, reconnect: { reconnecting = true },
                    openDesktop: { showingDesktop = true }, openNotebook: openMemory, openSpace: openSpace,
                    openProfile: openProfile, profileTransitionNamespace: profileTransitionNamespace,
                    canDictate: canDictate, dictate: dictate, stopPlayback: stopPlayback,
                    chatIsVisible: chatIsVisible && !showingDesktop && !showingTasks && !reconnecting, chatIsSelected: chatIsSelected,
                    composerFocusToken: composerFocusToken)
            } else {
                VStack(spacing: 24) {
                    RemoteAvatar(size: 120, active: chatIsVisible && !showingDesktop && !showingTasks && !reconnecting,
                        expression: .present, library: library, watchStatus: watchStatus,
                        requestWatchStatus: requestWatchStatus, openLibrary: openLibrary)
                    PhoneBrandWordmark(.momo, size: 26)
                        .accessibilityIdentifier("personalAgent.name")
                    Text("让生活成为你的上下文").phoneText(.title)
                    Button("开始配对") { agent.advanceSetup(.connect) }
                        .buttonStyle(ClientPrimaryButton()).accessibilityIdentifier("remote.connect")
                    if let failure = agent.failure { Text(failure).font(.footnote).foregroundStyle(.red) }
                }.padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .phonePageSurface()
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
        .overlay(alignment: .top) {
            if #available(iOS 26, *) {
                GlassEffectContainer(spacing: 12) { headerActions }
            } else {
                headerActions
            }
        }
        .onChange(of: showingDesktop) { _, value in agent.notifications.desktopVisible = value }
        .onChange(of: agent.notifications.navigationRevision) { _, _ in
            pendingJumpMessageID = nil
            pendingPrefillPrompt = nil
            showingDesktop = false
            showingTasks = false
        }
        .sheet(isPresented: $showingTasks, onDismiss: {
            tasksSheetDetent = .medium
            if let msgID = pendingJumpMessageID {
                pendingJumpMessageID = nil
                agent.store?.requestMessageFocus(msgID)
            }
            if let prompt = pendingPrefillPrompt {
                pendingPrefillPrompt = nil
                agent.store?.prefillDraftAndFocus(prompt)
            }
        }) {
            AgentActiveTasksSheet(
                store: agent.store,
                onJumpToMessage: { msgID in
                    pendingJumpMessageID = msgID
                    showingTasks = false
                },
                onPrefillChat: { prompt in
                    pendingPrefillPrompt = prompt
                    showingTasks = false
                }
            ) { isDetail in
                if isDetail { tasksSheetDetent = .large }
            }
            .presentationDetents([.medium, .large], selection: $tasksSheetDetent)
            .presentationDragIndicator(.visible)
            .presentationBackground(MoMoPalette.sheetBackdrop)
        }
        .fullScreenCover(isPresented: $reconnecting) { PhoneConnectionFlow(agent: agent, reconnecting: true, finish: { reconnecting = false }) }
        .fullScreenCover(isPresented: $showingDesktop) { PhoneDesktopView(agent: agent) }
    }

    private var headerActions: some View {
        HStack(spacing: 10) {
            headerButton("打开菜单", icon: "line.3.horizontal", id: "remote.drawer", action: openDrawer)
                .overlay(alignment: .topTrailing) {
                    PhoneSettingsUpdateDot(updater: updater)
                }
            Spacer()
            PhoneTasksHeaderButton(store: agent.store, reduceTransparency: reduceTransparency) {
                showingTasks = true
            }
            headerButton("电脑桌面", icon: "desktopcomputer", id: "remote.desktop") { showingDesktop = true }
        }.padding(.horizontal, 16).frame(height: 72)
    }

    private func headerButton(_ title: LocalizedStringKey, icon: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            headerSymbol(icon)
        }.buttonStyle(.plain).accessibilityLabel(title).accessibilityIdentifier(id)
    }

    @ViewBuilder private func headerSymbol(_ icon: String) -> some View {
        let symbol = Image(systemName: icon).font(.system(size: 20, weight: .regular))
            .foregroundStyle(MoMoPalette.ink).frame(width: 44, height: 44).contentShape(Circle())
        if reduceTransparency {
            symbol
                .background(MoMoPalette.paper, in: Circle())
                .overlay { Circle().strokeBorder(MoMoPalette.line, lineWidth: 0.5) }
        } else if #available(iOS 26, *) {
            symbol.glassEffect(.regular.interactive(), in: .circle)
        } else {
            symbol.background(.regularMaterial, in: Circle())
                .overlay { Circle().strokeBorder(MoMoPalette.line, lineWidth: 0.5) }
        }
    }
}

@MainActor @Observable
private final class ConversationViewportState {
    var frame: CGRect = .zero
}

/// Leaf button isolating `AgentActiveTasksSnapshot` (`tasks`/`sharedRuns`/`backgroundWork`)
/// from `PhoneRemoteView` so background task updates never re-diff the conversation or composer.
private struct PhoneTasksHeaderButton: View {
    let store: RemoteTaskStore?
    let reduceTransparency: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let snapshot = AgentActiveTasksSnapshot(store: store)
        let badge = snapshot.badgeText
        Button(action: action) {
            if let badge {
                tasksBadgeCapsule(badge, count: snapshot.count, hasAttention: snapshot.hasAttention)
            } else {
                headerSymbol("checklist")
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(snapshot.tooltipText)
        .accessibilityIdentifier("remote.tasks")
    }

    @ViewBuilder private func tasksBadgeCapsule(_ badge: String, count: Int, hasAttention: Bool) -> some View {
        let content = HStack(spacing: 6) {
            Image(systemName: "checklist")
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(MoMoPalette.ink)
            Text(badge)
                .font(.system(size: 11, weight: .bold).monospacedDigit())
                .foregroundStyle(MoMoPalette.canvas)
                .contentTransition(.numericText(value: Double(count)))
                .animation(
                    reduceMotion ? nil : .timingCurve(0.22, 1, 0.36, 1, duration: 0.22),
                    value: count
                )
                .padding(.horizontal, 6)
                .frame(minWidth: 19, minHeight: 19)
                .background(MoMoPalette.ink, in: Capsule())
                .overlay(alignment: .topTrailing) {
                    if hasAttention {
                        Circle()
                            .fill(MoMoPalette.amberDot)
                            .frame(width: 6.5, height: 6.5)
                            .overlay {
                                Circle().stroke(MoMoPalette.paper, lineWidth: 1.5)
                            }
                            .offset(x: 2.5, y: -2.5)
                    }
                }
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .contentShape(Capsule())
        if reduceTransparency {
            content
                .background(MoMoPalette.paper, in: Capsule())
                .overlay { Capsule().strokeBorder(MoMoPalette.line, lineWidth: 0.5) }
        } else if #available(iOS 26, *) {
            content.glassEffect(.regular.interactive(), in: .capsule)
        } else {
            content.background(.regularMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(MoMoPalette.line, lineWidth: 0.5) }
        }
    }

    @ViewBuilder private func headerSymbol(_ icon: String) -> some View {
        let symbol = Image(systemName: icon).font(.system(size: 20, weight: .regular))
            .foregroundStyle(MoMoPalette.ink).frame(width: 44, height: 44).contentShape(Circle())
        if reduceTransparency {
            symbol
                .background(MoMoPalette.paper, in: Circle())
                .overlay { Circle().strokeBorder(MoMoPalette.line, lineWidth: 0.5) }
        } else if #available(iOS 26, *) {
            symbol.glassEffect(.regular.interactive(), in: .circle)
        } else {
            symbol.background(.regularMaterial, in: Circle())
                .overlay { Circle().strokeBorder(MoMoPalette.line, lineWidth: 0.5) }
        }
    }
}

private struct RemoteConversationView: View {
    let store: RemoteTaskStore
    let agent: PhoneRemoteAgent
    let library: LibraryModel?
    let watchStatus: WatchStatusObservation?
    let requestWatchStatus: ((Bool) -> Void)?
    let openLibrary: () -> Void
    let openToday: () -> Void
    let reconnect: () -> Void
    let openDesktop: () -> Void
    let openNotebook: (String?) -> Void
    let openSpace: () -> Void
    let openProfile: () -> Void
    var profileTransitionNamespace: Namespace.ID? = nil
    let canDictate: (() -> Bool)?
    let dictate: (@Sendable ([Float]) async throws -> String)?
    let stopPlayback: () async -> Void
    let chatIsVisible: Bool
    let chatIsSelected: Bool
    var composerFocusToken: UInt64 = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var parentOpenURL
    @State private var composerScroll = ComposerScroll()
    @State private var composerController = NativeComposerController()
    @State private var composerEditingState = ComposerEditingState()
    @State private var composerBridge = ComposerHostBridge()
    @State private var sendFailure: String?
    @State private var viewportState = ConversationViewportState()
    @State private var previewAttachment: AgentAttachment?
    @State private var previewAttachmentAction: ChatAttachmentAction = .preview
    @State private var dismissedBriefingCardIDs: Set<String> = DreamDismissedCardsStore.load()
    @State private var previewingMemoryNote: ContextMemory?
    @State private var inspectingWorkDetail: PresentedWorkDetail?
    @State private var pendingWorkJumpMessageID: String?
    @State private var reportingTarget: ContentReportTarget?
    @State private var safetyBlockAlert: String?

    private var identityActive: Bool {
        chatIsVisible && previewAttachment == nil && previewingMemoryNote == nil
    }

    private func syncComposerBridgeCallbacks() {
        let canDictateCheck = canDictate
        let dictateHandler = dictate
        composerBridge.canDictate = {
            if let canDictateCheck { return canDictateCheck() }
            return dictateHandler != nil
        }
        composerBridge.dictate = dictateHandler
        composerBridge.stopPlayback = stopPlayback
        composerBridge.onCompose = { [composerScroll] in
            composerScroll.requestLatest()
        }
        composerBridge.onEndEditing = { [agent] in
            agent.uploadKeyboardDiagnosticsIfNeeded()
        }
        composerBridge.onBottomInsetChange = { [composerScroll] inset in
            composerScroll.setBottomInset(inset)
        }
        composerBridge.onJumpToBottom = { [composerScroll] in
            composerScroll.requestAnimatedJumpToBottom()
        }
        composerScroll.onScrollViewChange = { [composerBridge] scrollView in
            composerBridge.setTranscriptScrollView(scrollView)
        }
        composerBridge.onSent = { [composerScroll, agent] in
            sendFailure = nil
            composerScroll.requestLatest()
            agent.connectionManager.wakeIfBackedOff()
        }
        composerBridge.onPreviewAttachment = {
            previewAttachmentAction = .preview
            previewAttachment = $0
        }
        composerBridge.onError = { sendFailure = $0 }
    }

    var body: some View {
        let isEmpty = store.isEmpty
        let voiceInputEnabled = chatIsVisible && previewAttachment == nil && previewingMemoryNote == nil
        let _ = syncComposerBridgeCallbacks()
        ChatKeyboardDockedContainer(
            store: store,
            composerController: composerController,
            editingState: composerEditingState,
            bridge: composerBridge,
            prompt: String(localized: "发消息给 MoMo"),
            onSend: {
                do {
                    try store.enqueue()
                    composerBridge.onSent()
                    Task { await store.refresh(userInitiated: true) }
                } catch let error as RemoteTaskStore.StoreError {
                    if case .contentPolicyBlocked(let message) = error {
                        safetyBlockAlert = message
                    }
                    composerBridge.onError(error.localizedDescription)
                } catch {
                    composerBridge.onError(error.localizedDescription)
                }
            }
        ) {
            VStack(spacing: 0) {
                if isEmpty {
                    identityHeader(isEmpty: true, active: identityActive)
                } else {
                    PhoneHeaderViewport(extendBottomEdge: true) { inset, bottomInset in
                        PhoneTranscriptHost(
                            store: store,
                            agent: agent,
                            composerScroll: composerScroll,
                            chatIsVisible: chatIsVisible && previewAttachment == nil && previewingMemoryNote == nil,
                            chatIsSelected: chatIsSelected,
                            headerInset: inset,
                            bottomInset: bottomInset,
                            openLibrary: openLibrary,
                            onPreviewAttachment: { item, action in
                                previewAttachmentAction = action
                                previewAttachment = item
                            },
                            onOpenWorkDetail: { workID in
                                inspectingWorkDetail = .resolve(workID, in: store)
                            },
                            onDismissKeyboard: { composerController.dismissFromTranscriptDrag() },
                            onJumpStateChange: { composerBridge.updateJumpState($0) },
                            onSentQuickReply: {
                                composerScroll.requestLatest()
                                sendFailure = nil
                                agent.connectionManager.wakeIfBackedOff()
                            },
                            onReportMessage: { mid in
                                reportingTarget = ContentReportTarget(id: mid, kind: .chatMessage)
                            },
                            onOpenSpace: openSpace,
                            onSafetyBlocked: { message in
                                safetyBlockAlert = message
                                sendFailure = message
                            },
                            onError: { sendFailure = $0 }
                        )
                    }
                    .phoneScrollHeader { identityHeader(isEmpty: false, active: identityActive) }
                }
                PhoneHomeSuggestionsHost(
                    store: store,
                    agent: agent,
                    compact: !isEmpty,
                    dismissedBriefingCardIDs: $dismissedBriefingCardIDs,
                    onSent: {
                        sendFailure = nil
                        composerScroll.requestLatest()
                        agent.connectionManager.wakeIfBackedOff()
                    },
                    onOpenToday: openToday,
                    onOpenNotebook: { openNotebook(nil) },
                    onSafetyBlocked: { message in
                        safetyBlockAlert = message
                        sendFailure = message
                    },
                    onError: { sendFailure = $0 }
                )
                PhoneTaskControlsHost(
                    store: store,
                    viewportState: viewportState,
                    onControlVisibility: agent.notifications.controlVisible,
                    openDesktop: openDesktop
                )
                PhoneTaskRecoveryHost(
                    store: store,
                    agent: agent,
                    reconnect: reconnect
                )
                PhoneComposerFailureHost(
                    store: store,
                    agent: agent,
                    sendFailure: sendFailure
                )
            }
            .background {
                PhoneConversationViewportObserver(store: store, viewportState: viewportState)
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: isEmpty)
        }
        .onChange(of: composerFocusToken &+ store.composerFocusRevision, initial: true) { _, token in
            if composerBridge.focusRequestToken != token {
                composerBridge.focusRequestToken = token
            }
        }
        .onChange(of: voiceInputEnabled, initial: true) { _, enabled in
            if composerBridge.voiceInputEnabled != enabled {
                composerBridge.voiceInputEnabled = enabled
            }
        }
        .onChange(of: isEmpty, initial: true) { _, empty in
            if empty {
                composerBridge.updateJumpState(.hidden)
            }
        }
        .onChange(of: chatIsVisible) { _, visible in
            if !visible {
                composerController.blur(reason: "chatNotVisible")
                composerBridge.updateJumpState(.hidden)
            }
        }
        .onChange(of: previewAttachment != nil) { _, presenting in
            if presenting {
                composerController.blur(reason: "previewAttachment")
            } else {
                previewAttachmentAction = .preview
            }
        }
        .onChange(of: previewingMemoryNote != nil) { _, presenting in
            if presenting { composerController.blur(reason: "previewMemory") }
        }
        .onChange(of: agent.notifications.navigationRevision) { _, _ in
            if agent.notifications.focusedTarget?.messageID == nil && store.pendingMessageFocus == nil {
                composerScroll.requestLatest()
            }
        }
        .task {
            guard agent.connectionManager.state == .ready else { return }
            async let memories: Void = agent.context?.refreshMemories(minimumInterval: 15) ?? ()
            async let reading: Void = agent.interestReading.refresh(minimumInterval: 60)
            await memories
            await reading
        }
        .clientAttachmentPreviewPresenter(
            $previewAttachment,
            initialAction: previewAttachmentAction,
            store: store,
            spaceContext: previewAttachment.map { att in
                AttachmentSpaceContext(
                    spaceStore: agent.space,
                    itemID: SpaceItem.attachmentItemID(for: att.id),
                    title: att.displayTitleWithoutExtension,
                    messageID: nil,
                    onAskMoMo: {
                        let title = att.displayTitleWithoutExtension
                        previewAttachment = nil
                        store.prefillDraftAndFocus(String(localized: "结合「\(title)」，帮我继续细化一下："))
                    },
                    onJumpToMessage: nil
                )
            }
        )
        .sheet(item: $previewingMemoryNote) { note in
            MemoryNotePreviewSheet(
                memory: note,
                allMemories: agent.context?.memories ?? [],
                onOpenFullNotebook: { openNotebook($0) }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $inspectingWorkDetail, onDismiss: {
            if let msgID = pendingWorkJumpMessageID {
                pendingWorkJumpMessageID = nil
                store.requestMessageFocus(msgID)
            }
        }) { item in
            AgentTaskDetailView(
                store: store,
                initialWork: item.work,
                onJumpToMessage: { msgID in
                    pendingWorkJumpMessageID = msgID
                    inspectingWorkDetail = nil
                },
                onDismissSheet: { inspectingWorkDetail = nil }
            )
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $reportingTarget) { target in
            ContentReportSheet(target: target)
        }
        .alert(
            "内容安全提示",
            isPresented: Binding(
                get: { safetyBlockAlert != nil },
                set: { if !$0 { safetyBlockAlert = nil } }
            )
        ) {
            Button("知道了", role: .cancel) { safetyBlockAlert = nil }
        } message: {
            Text(safetyBlockAlert ?? "")
        }
        .environment(\.openURL, OpenURLAction { url in
            if let workID = AgentWorkLinkResolver.workID(from: url) {
                inspectingWorkDetail = .resolve(workID, in: store)
                return .handled
            }
            guard DreamMemoryLinkResolver.isMemoryURL(url) else {
                parentOpenURL(url)
                return .handled
            }
            let memories = agent.context?.memories ?? []
            if let matched = DreamMemoryLinkResolver.resolve(url: url, in: memories) {
                previewingMemoryNote = matched
            } else {
                Task {
                    await agent.context?.refreshMemories()
                    if let matched = DreamMemoryLinkResolver.resolve(url: url, in: agent.context?.memories ?? []) {
                        previewingMemoryNote = matched
                    } else {
                        openNotebook(nil)
                    }
                }
            }
            return .handled
        })
    }

    private func identityHeader(isEmpty: Bool, active: Bool) -> some View {
        RemoteIdentityHeader(
            isEmpty: isEmpty,
            active: active,
            editingState: composerEditingState,
            store: store,
            library: library,
            watchStatus: watchStatus,
            requestWatchStatus: requestWatchStatus,
            openLibrary: openLibrary,
            openProfile: openProfile,
            profileTransitionNamespace: profileTransitionNamespace
        )
    }
}

/// Leaf banner isolating recording-reference and store interaction failures from `RemoteConversationView`.
private struct PhoneComposerFailureHost: View {
    let store: RemoteTaskStore
    let agent: PhoneRemoteAgent
    let sendFailure: String?

    var body: some View {
        if let failure = agent.recordingReferenceFailure ?? sendFailure ?? store.interactionFailure {
            Text(failure).foregroundStyle(.red).font(.footnote)
        }
    }
}

/// Leaf host isolating `connectionManager.state` & diagnosis changes from `RemoteConversationView`.
private struct PhoneTaskRecoveryHost: View {
    let store: RemoteTaskStore
    let agent: PhoneRemoteAgent
    let reconnect: () -> Void

    var body: some View {
        RemoteTaskRecoveryView(
            store: store,
            connectionStatus: .init(
                isConnecting: agent.connectionManager.state == .checking && !agent.connectionManager.isProbingLiveSession,
                suppressCalmConnectingBanner: true,
                isWaitingForNetwork: agent.connectionManager.state == .waitingForNetwork,
                isRetrying: agent.connectionManager.state == .retrying,
                isUnavailable: agent.connectionManager.state == .unavailable,
                isAuthenticationRequired: agent.connectionManager.state == .authenticationRequired,
                isSilentRecovering: agent.connectionManager.isSilentRecovering,
                diagnosis: agent.connectionManager.diagnosis,
                hostStall: agent.connectionManager.lastHostStall,
                onDismissHostStall: { agent.connectionManager.dismissHostStall() }
            ),
            reconnect: reconnect,
            retry: { await agent.reconnect() }
        )
    }
}

/// Leaf header rendering the MoMo avatar and wordmark cleanly without broadcasting transient
/// transport-layer probing states (Mac-as-Backend UX: chat stays calm like a cloud messaging app).
private struct RemoteIdentityHeader: View {
    let isEmpty: Bool
    let active: Bool
    let editingState: ComposerEditingState
    let store: RemoteTaskStore
    let library: LibraryModel?
    let watchStatus: WatchStatusObservation?
    let requestWatchStatus: ((Bool) -> Void)?
    let openLibrary: () -> Void
    let openProfile: () -> Void
    var profileTransitionNamespace: Namespace.ID? = nil
    @Environment(EarphoneCaptureRuntime.self) private var earphone: EarphoneCaptureRuntime?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var badgeGuidePending = PhoneOnboardingState.isHomeBadgeGuidePending()

    private var avatarExpression: PersonalAgentExpression {
        store.hasActiveTask ? .working : .present
    }

    private var showsBadgeGuide: Bool {
        isEmpty && badgeGuidePending
    }

    private func dismissBadgeGuide() {
        guard badgeGuidePending else { return }
        PhoneOnboardingState.setHomeBadgeGuidePending(false)
        withAnimation(reduceMotion ? nil : .timingCurve(0.22, 1, 0.36, 1, duration: 0.36)) {
            badgeGuidePending = false
        }
    }

    var body: some View {
        // Pause the Avatar WKWebView while the keyboard/IME is active (or Profile overlays chat,
        // which drives `active = chatIsVisible == false`) while keeping it mounted so
        // opening/dismissing Profile never destroys & reloads the WKWebView.
        VStack(spacing: 6) {
            avatarTriggerCluster
            if showsBadgeGuide {
                HomeBadgeGuideView(
                    usesPhoneCapture: earphone?.settings.device.capturesOnPhone == true,
                    onDismiss: dismissBadgeGuide
                )
                .transition(.opacity.combined(with: .offset(y: -6)))
            }
        }
        .frame(maxWidth: .infinity)
        .frame(maxHeight: isEmpty ? .infinity : nil)
        .padding(.bottom, isEmpty ? 0 : 8)
        .onChange(of: isEmpty, initial: true) { _, empty in
            if !empty { dismissBadgeGuide() }
        }
    }

    @ViewBuilder
    private var avatarTriggerCluster: some View {
        let avatarActive = active && !editingState.isEditing
        let cluster = VStack(spacing: 6) {
            RemoteAvatar(
                size: isEmpty ? 144 : 84,
                active: avatarActive,
                expression: avatarExpression,
                deferColdMount: true,
                highlightBadge: showsBadgeGuide,
                onBadgeTap: dismissBadgeGuide,
                onAvatarTap: openProfile,
                library: library,
                watchStatus: watchStatus,
                requestWatchStatus: requestWatchStatus,
                openLibrary: openLibrary
            )
            Button(action: openProfile) {
                PhoneBrandWordmark(.momo, size: isEmpty ? 22 : 14)
                    .accessibilityIdentifier("personalAgent.name")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("进入 MoMo 个人主页")
        }
        if let profileTransitionNamespace {
            cluster.matchedTransitionSource(id: "momo.profile.avatar", in: profileTransitionNamespace) { config in
                config.background(.clear)
            }
        } else {
            cluster
        }
    }
}

private struct PhoneTranscriptHost: View {
    let store: RemoteTaskStore
    let agent: PhoneRemoteAgent
    let composerScroll: ComposerScroll
    let chatIsVisible: Bool
    let chatIsSelected: Bool
    let headerInset: CGFloat
    let bottomInset: CGFloat
    let openLibrary: () -> Void
    let onPreviewAttachment: (AgentAttachment?, ChatAttachmentAction) -> Void
    var onOpenWorkDetail: ((String) -> Void)? = nil
    let onDismissKeyboard: () -> Void
    let onJumpStateChange: (ChatJumpButtonState) -> Void
    let onSentQuickReply: () -> Void
    let onReportMessage: (String) -> Void
    let onOpenSpace: () -> Void
    let onSafetyBlocked: (String) -> Void
    let onError: (String?) -> Void

    var body: some View {
        let reportStore = ContentSafetyReportStore.shared
        let snapshot = ChatRenderSnapshot(
            store: store,
            readingPosition: agent.readingPosition,
            notificationTarget: agent.notifications.focusedTarget
        )
        ChatRendererView(
            snapshot: snapshot,
            composerScroll: composerScroll,
            isChatVisible: chatIsVisible,
            isChatSelected: chatIsSelected,
            headerInset: headerInset,
            bottomInset: bottomInset,
            useNativeJumpButton: true,
            onJumpStateChange: onJumpStateChange,
            onReadingPosition: agent.rememberReadingPosition,
            onAttachment: { id in onPreviewAttachment(store.attachment(id: id), .preview) },
            onAttachmentAction: { id, action in onPreviewAttachment(store.attachment(id: id), action) },
            onCancelAttachmentUpload: { id in _ = store.cancelAttachmentUpload(attachmentID: id) },
            onRetryMessage: { id in
                do {
                    if try store.reselectRecording(id: id) {
                        onError(nil)
                        openLibrary()
                    } else {
                        Task { await store.checkAgain(id: id) }
                    }
                } catch {
                    onError(error.localizedDescription)
                }
            },
            onQuickReply: { text in
                do {
                    try store.enqueueIndependentMessage(text)
                    onSentQuickReply()
                } catch let error as RemoteTaskStore.StoreError {
                    if case .contentPolicyBlocked(let message) = error {
                        onSafetyBlocked(message)
                    } else {
                        onError(error.localizedDescription)
                    }
                } catch {
                    onError(error.localizedDescription)
                }
            },
            onMessageFeedback: { messageID, reaction in
                Task { await store.setMessageFeedback(messageID: messageID, reaction: reaction) }
            },
            onChoiceDecision: { decision in
                if decision.disposition == "proceed" {
                    onSentQuickReply()
                }
                Task { _ = await store.respondToChoice(decision) }
            },
            onReplyToMessage: { reference, focusComposer in
                store.beginReply(to: reference, focusComposer: focusComposer)
            },
            onOpenWorkDetail: onOpenWorkDetail,
            onRequestComposerFocus: {
                store.requestComposerFocus()
            },
            spaceStore: agent.space,
            onOpenSpace: onOpenSpace,
            hiddenMessageIDs: reportStore.hiddenItemIDs,
            onReportMessage: onReportMessage,
            onLoadOlder: {
                Task { await store.loadOlderPage() }
            },
            onDismissKeyboard: onDismissKeyboard
        )
    }
}

private struct PhoneHomeSuggestionsHost: View {
    let store: RemoteTaskStore
    let agent: PhoneRemoteAgent
    let compact: Bool
    @Binding var dismissedBriefingCardIDs: Set<String>
    let onSent: () -> Void
    let onOpenToday: () -> Void
    let onOpenNotebook: () -> Void
    let onSafetyBlocked: (String) -> Void
    let onError: (String) -> Void

    private var briefingDocument: DreamBriefingDocument? {
        agent.context?.cachedFallbackBriefing
    }

    var body: some View {
        if !store.hasDraftContent,
           !store.hasActiveTask,
           let doc = briefingDocument,
           !doc.cards.filter({ !$0.isDismissed(in: dismissedBriefingCardIDs, headline: doc.headline) }).isEmpty {
            DreamHomeCardsSection(
                document: doc,
                dismissedIDs: $dismissedBriefingCardIDs,
                compact: compact,
                onSelectCard: { card in
                    do {
                        try store.enqueueIndependentMessage(card.prompt)
                        onSent()
                        Task { await store.refresh(userInitiated: true) }
                    } catch let error as RemoteTaskStore.StoreError {
                        if case .contentPolicyBlocked(let message) = error {
                            onSafetyBlocked(message)
                        } else {
                            onError(error.localizedDescription)
                        }
                    } catch {
                        onError(error.localizedDescription)
                    }
                },
                onOpenBriefing: onOpenToday,
                onOpenNotebook: onOpenNotebook
            )
            .padding(.top, compact ? 8 : 0)
            .padding(.bottom, 8)
        }
    }
}

/// Measures `RemoteConversationView`'s global frame ONLY while pending task controls exist,
/// avoiding redundant geometry callbacks on every keyboard expand/collapse during normal chat.
private struct PhoneConversationViewportObserver: View {
    let store: RemoteTaskStore
    let viewportState: ConversationViewportState

    var body: some View {
        if PhoneTaskControlsHost.hasPendingControls(in: store) {
            Color.clear
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                    viewportState.frame = $0
                }
        }
    }
}

private struct PhoneTaskControlsHost: View {
    let store: RemoteTaskStore
    let viewportState: ConversationViewportState
    let onControlVisibility: (AgentRun, AgentControl, Bool) -> Void
    let openDesktop: () -> Void

    static func hasPendingControls(in store: RemoteTaskStore) -> Bool {
        store.sharedRuns.contains {
            !$0.isTerminal && ($0.pendingControls?.isEmpty == false ||
                ["computer", "computer_human"].contains($0.waitReason ?? ""))
        } || store.backgroundWork.contains(where: \.isPending)
          || store.tasks.contains { $0.deliveryFailed && $0.needsReview && $0.targetRunID != nil }
          || !store.rejectedSharedSupplements.isEmpty
    }

    var body: some View {
        if Self.hasPendingControls(in: store) {
            RemoteTaskControlsView(
                store: store,
                viewport: viewportState.frame,
                onControlVisibility: onControlVisibility,
                openDesktop: openDesktop
            )
        }
    }
}

private struct RemoteAvatar: View {
    let size: CGFloat
    let active: Bool
    var expression: PersonalAgentExpression = .present
    var deferColdMount = false
    var highlightBadge = false
    var onBadgeTap: () -> Void = {}
    var onAvatarTap: () -> Void = {}
    let library: LibraryModel?
    let watchStatus: WatchStatusObservation?
    let requestWatchStatus: ((Bool) -> Void)?
    let openLibrary: () -> Void
    @Environment(EarphoneCaptureRuntime.self) private var earphone: EarphoneCaptureRuntime?
    var body: some View {
        PersonalAgentSlot(size: size, active: active, playful: size >= 120, expression: expression, deferColdMount: deferColdMount, action: onAvatarTap)
            .watchStatusRefresh(requestWatchStatus, active: active, initialViewing: false, continuousViewing: false, intervalSeconds: 6)
            .frame(height: size * (72.0 / 84.0), alignment: .top)
            .overlay(alignment: .bottomTrailing) {
                if let earphone, earphone.settings.device.capturesOnPhone {
                    RemoteEarphoneBadgeHost(earphone: earphone, highlightAttention: highlightBadge, onTap: onBadgeTap, openLibrary: openLibrary)
                } else {
                    RemoteWatchBadgeHost(active: active, highlightAttention: highlightBadge, onTap: onBadgeTap, library: library, fallbackWatchStatus: watchStatus,
                                         requestWatchStatus: requestWatchStatus, openLibrary: openLibrary)
                }
            }
    }
}

/// Leaf view isolating EarphoneCaptureRuntime state updates from the Avatar and Chat hierarchy.
private struct RemoteEarphoneBadgeHost: View {
    let earphone: EarphoneCaptureRuntime
    var highlightAttention = false
    var onTap: () -> Void = {}
    let openLibrary: () -> Void
    @State private var showingStatus = false

    var body: some View {
        let status = EarphoneStatusPresentation(earphone)
        Button {
            onTap()
            showingStatus.toggle()
        } label: {
            ZStack {
                BadgeAttentionPulseRing(active: highlightAttention)
                HStack(spacing: 2) {
                    Image(systemName: status.device.symbol).font(.system(size: 11, weight: .medium))
                    Circle().fill(status.indicatorColor).frame(width: 5, height: 5)
                }.foregroundStyle(MoMoPalette.ink).padding(4)
                    .background(MoMoPalette.paper, in: Capsule())
                    .overlay { Capsule().strokeBorder(MoMoPalette.line, lineWidth: 1) }
            }
            .frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel(status.title).accessibilityValue(status.indicator.title)
            .accessibilityHint(String(localized: "查看 iPhone 录音状态"))
            .accessibilityIdentifier("assistant.earphoneStatus")
            .popover(isPresented: $showingStatus, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
                EarphoneStatusPopover(runtime: earphone) { showingStatus = false; openLibrary() }
                    .presentationCompactAdaptation(.popover)
            }
            .offset(x: 8, y: 8)
    }
}

/// Leaf view isolating 5-second WatchStatusObservation ticks from PhoneRootView, Chat, and Avatar WKWebView.
private struct RemoteWatchBadgeHost: View {
    let active: Bool
    var highlightAttention = false
    var onTap: () -> Void = {}
    let library: LibraryModel?
    let fallbackWatchStatus: WatchStatusObservation?
    let requestWatchStatus: ((Bool) -> Void)?
    let openLibrary: () -> Void
    @State private var showingStatus = false

    private var currentWatchStatus: WatchStatusObservation? {
        library?.watchStatus ?? fallbackWatchStatus
    }

    var body: some View {
        let observation = currentWatchStatus
        TimelineView(.periodic(from: .now, by: active ? 5 : 3600)) { clock in
            let status = WatchStatusPresentation(observation: observation, now: clock.date)
            Button {
                onTap()
                showingStatus.toggle()
            } label: {
                ZStack {
                    BadgeAttentionPulseRing(active: highlightAttention)
                    HStack(spacing: 2) {
                        Image(systemName: "applewatch").font(.system(size: 11, weight: .medium))
                        Circle().fill(status.indicatorColor).frame(width: 5, height: 5)
                    }.foregroundStyle(MoMoPalette.ink).padding(4)
                        .background(MoMoPalette.paper, in: Capsule())
                        .overlay { Capsule().strokeBorder(MoMoPalette.line, lineWidth: 1) }
                }
                .frame(width: 44, height: 44).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel(status.title).accessibilityValue(status.indicator.title)
                .accessibilityHint("查看录音与同步状态").accessibilityIdentifier("assistant.watchStatus")
                .popover(isPresented: $showingStatus, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
                    WatchStatusPopover(observation: observation, requestWatchStatus: requestWatchStatus) { showingStatus = false; openLibrary() }
                        .presentationCompactAdaptation(.popover)
                }
        }.offset(x: 8, y: 8)
    }
}

struct PhoneMacConnectionView: View {
    @Bindable var agent: PhoneRemoteAgent
    var showsDoneButton = true
    @Environment(\.dismiss) private var dismiss
    @State private var pairing = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                PhoneSettingsSection(title: "这台 Mac") {
                    PhoneSettingsSurface {
                        PhoneSettingsLinkRow(title: "配对状态", value: agent.connection == nil ? "尚未配对" : "已配对", disclosure: false)
                            .accessibilityIdentifier("remote.deviceState")
                        if agent.connection != nil {
                            Divider().padding(.leading, 18)
                            PhoneSettingsLinkRow(title: "连接状态", value: connectionLabel, disclosure: false)
                        }
                        Divider().padding(.leading, 18)
                        if needsPairing {
                            Button { pairing = true } label: {
                                PhoneSettingsLinkRow(title: agent.connection == nil ? "扫码配对" : "重新配对", symbol: "qrcode")
                            }.accessibilityIdentifier("remote.pairDevice")
                        } else {
                            Button { Task { await agent.reconnect() } } label: {
                                HStack {
                                    PhoneSettingsLinkRow(title: agent.connecting ? "正在重连" : "重新连接", symbol: "arrow.clockwise", disclosure: false)
                                    if agent.connecting { ProgressView().padding(.trailing, 18) }
                                }
                            }.disabled(agent.connecting).accessibilityIdentifier("remote.reconnectDevice")
                        }
                    }
                    if let failure = agent.failure { Text(failure).phoneText(.metadata).foregroundStyle(MoMoPalette.failure) }
                    else if let headline = agent.connectionManager.diagnosis?.headline {
                        Text(headline).phoneText(.metadata).foregroundStyle(MoMoPalette.muted)
                    }
                }
                if let endpoint = agent.connection?.baseURL {
                    PhoneSettingsSection(title: "网络") {
                        PhoneSettingsSurface {
                            if agent.connection?.network == "relay" {
                                PhoneSettingsLinkRow(title: "加密中继", value: "端到端加密", disclosure: false)
                                    .accessibilityIdentifier("remote.networkRoute")
                            } else if agent.connection?.network == "tailscale" {
                                PhoneSettingsLinkRow(title: "Tailscale", value: agent.tailnet.state == "Running" ? "已连接私网" : "等待连接", disclosure: false)
                                    .accessibilityIdentifier("remote.networkRoute")
                            } else {
                                PhoneSettingsLinkRow(title: "传输方式", value: agent.connection?.primaryRoute.kind.displayName ?? "HTTPS 直连", disclosure: false)
                                    .accessibilityIdentifier("remote.networkRoute")
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                Text("地址").phoneText(.metadata).foregroundStyle(MoMoPalette.muted)
                                Text(endpoint.absoluteString).phoneText(.metadata).textSelection(.enabled)
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
                        }
                    }
                }
                PhoneSettingsSection(title: "连接管理") {
                    PhoneSettingsSurface {
                        if agent.connection != nil && !needsPairing {
                            Button { pairing = true } label: { PhoneSettingsLinkRow(title: "重新配对", symbol: "qrcode") }
                                .accessibilityIdentifier("remote.pairDevice")
                            Divider().padding(.leading, 18)
                        }
                        NavigationLink { PhoneManualConnectionView(agent: agent) } label: {
                            PhoneSettingsLinkRow(title: "手动配置")
                        }.accessibilityIdentifier("remote.manualConnection")
                    }
                }
            }.buttonStyle(.plain).padding(24)
        }
        .phonePageSurface()
        .fullScreenCover(isPresented: $pairing) { PhoneConnectionFlow(agent: agent, reconnecting: true, finish: { pairing = false }) }
        .navigationTitle("Mac 连接").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsDoneButton { ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } } }
        }
    }

    private var needsPairing: Bool { agent.connection == nil || agent.store?.connectionState == .authenticationRequired }
    private var connectionLabel: String {
        if agent.pairingInProgress { return String(localized: "正在连接") }
        guard agent.connection != nil else { return String(localized: "暂未连接") }
        return agent.connectionManager.state.label
    }
}

private struct PhoneManualConnectionView: View {
    let agent: PhoneRemoteAgent
    @Environment(\.dismiss) private var dismiss
    @State private var configuration = ""
    @State private var credential = ""

    var body: some View {
        Form {
            Section {
                TextEditor(text: $configuration).frame(minHeight: 180).font(.system(.footnote, design: .monospaced))
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .accessibilityLabel("连接信息").accessibilityIdentifier("remote.connectionJSON")
            } header: { Text("连接信息") } footer: { Text("粘贴 Mac 提供的连接信息。") }
            Section {
                SecureField("设备密钥", text: $credential).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("remote.credential")
            } footer: { Text("密钥保存在这台手机的钥匙串中。") }
            Section {
                Button(agent.pairingInProgress ? "正在连接…" : "保存") {
                    Task {
                        if await agent.connect(configuration: configuration, credential: credential) {
                            credential = ""; dismiss()
                        }
                    }
                }.disabled(agent.pairingInProgress || credential.isEmpty || configuration.isEmpty)
                    .accessibilityIdentifier("remote.saveConnection")
                if let failure = agent.failure { Text(failure).font(.footnote).foregroundStyle(.red) }
            }
        }
        .scrollContentBackground(.hidden)
        .phonePageSurface()
        .tint(MoMoPalette.ink)
        .navigationTitle("手动配置")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if let connection = agent.connection,
               let data = try? JSONEncoder().encode(connection), let value = String(data: data, encoding: .utf8) {
                configuration = value
            }
        }
    }
}

import SwiftUI
#if os(macOS)
import WebKit
import OSLog
#endif
import MoMoAgentClient
import MoMoContracts

struct ChatScrollRequest: Equatable {
    enum Destination { case entry, resumeTab, latest }
    let destination: Destination
    let id = UUID()
}

/// Only the renderer observes scroll changes. Focusing the editor must not rebuild the transcript snapshot.
@MainActor @Observable
final class ComposerScroll {
    private(set) var revision = 0
    @ObservationIgnored private(set) var bottomInset: CGFloat = 0
    @ObservationIgnored var onBottomInsetChange: ((CGFloat) -> Void)?
    @ObservationIgnored var onAnimatedJumpToBottom: (() -> Void)?
    #if os(iOS)
    @ObservationIgnored weak var scrollView: UIScrollView?
    @ObservationIgnored var onScrollViewChange: ((UIScrollView?) -> Void)?

    func setScrollView(_ scrollView: UIScrollView?) {
        guard self.scrollView !== scrollView else { return }
        self.scrollView = scrollView
        onScrollViewChange?(scrollView)
    }
    #endif

    func requestLatest() { revision &+= 1 }

    /// Smoothly jumps to the latest message using the renderer's native jump motion (used by the
    /// iOS floating Liquid Glass jump-to-bottom button without triggering SwiftUI view diffs).
    func requestAnimatedJumpToBottom() {
        if let onAnimatedJumpToBottom {
            onAnimatedJumpToBottom()
        } else {
            requestLatest()
        }
    }

    /// Updates bottom clearance imperatively without triggering SwiftUI view diffs or frame resizes.
    func setBottomInset(_ inset: CGFloat) {
        let clamped = max(0, inset.rounded())
        guard abs(bottomInset - clamped) > 0.5 else { return }
        bottomInset = clamped
        onBottomInsetChange?(clamped)
    }
}

/// Offline presentation surface. It cannot execute agent tools or access provider configuration.
struct ChatRendererView: View {
    let snapshot: ChatRenderSnapshot
    var composerScroll: ComposerScroll?
    var isChatVisible = true
    var isChatSelected = true
    var headerInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    #if os(iOS)
    var useNativeJumpButton = false
    var onJumpStateChange: ((ChatJumpButtonState) -> Void)? = nil
    #endif
    var onRegenerate: (String) -> Void = { _ in }
    var onReadingPosition: (ChatReadingPosition) -> Void = { _ in }
    var onSystemAction: (UUID) -> Void = { _ in }
    var onAttachment: (UUID) -> Void = { _ in }
    var onAttachmentAction: ((UUID, ChatAttachmentAction) -> Void)? = nil
    var onCancelAttachmentUpload: (UUID) -> Void = { _ in }
    var onRetryMessage: (UUID) -> Void = { _ in }
    var onQuickReply: (String) -> Void = { _ in }
    var onMessageFeedback: (String, String?) -> Void = { _, _ in }
    var onChoiceDecision: (ChatChoiceDecisionRequest) -> Void = { _ in }
    var onReplyToMessage: ((ChatReplyReference, Bool) -> Void)? = nil
    var onOpenWorkDetail: ((String) -> Void)? = nil
    var onRequestComposerFocus: (() -> Void)? = nil
    var spaceStore: SpaceStore? = nil
    var onOpenSpace: (() -> Void)? = nil
    var hiddenMessageIDs: Set<String> = []
    var onReportMessage: ((String) -> Void)? = nil
    var onLoadOlder: (() -> Void)? = nil
    var onDismissKeyboard: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @ScaledMetric(relativeTo: .body) private var fontSize = Double(PhoneTextStyle.body.size)
    @State private var scrollRequest = ChatScrollRequest(destination: .entry)
    #if os(macOS)
    @State private var renderingFailed = false
    @State private var rendererReady = ChatWebSurface.hasWarmRenderedView
    @State private var nativeFocusedRequest: String?
    @State private var nativeEntryPlaced = false
    #endif

    var body: some View {
        #if os(iOS)
        NativeChatSurface(
            snapshot: snapshot,
            scrollRequest: scrollRequest,
            composerScroll: composerScroll,
            dark: colorScheme == .dark,
            reduceMotion: reduceMotion,
            scale: CGFloat(fontSize / Double(PhoneTextStyle.body.size)),
            headerInset: headerInset,
            baseBottomInset: bottomInset,
            active: isChatVisible && scenePhase == .active,
            open: { openURL($0) },
            regenerate: onRegenerate,
            readingPosition: onReadingPosition,
            systemAction: onSystemAction,
            attachment: onAttachment,
            attachmentAction: onAttachmentAction,
            cancelAttachmentUpload: onCancelAttachmentUpload,
            retryMessage: onRetryMessage,
            quickReply: onQuickReply,
            messageFeedback: onMessageFeedback,
            choiceDecision: onChoiceDecision,
            onReplyToMessage: onReplyToMessage,
            onOpenWorkDetail: onOpenWorkDetail,
            onRequestComposerFocus: onRequestComposerFocus,
            spaceStore: spaceStore,
            onOpenSpace: onOpenSpace,
            hiddenMessageIDs: hiddenMessageIDs,
            onReportMessage: onReportMessage,
            loadOlder: onLoadOlder,
            dismissKeyboard: onDismissKeyboard,
            onJumpStateChange: onJumpStateChange
        )
        .background(MoMoPalette.canvas)
        .phoneSoftTopEdge()
        .onChange(of: isChatSelected) { _, selected in
            if selected { scrollRequest = ChatScrollRequest(destination: .resumeTab) }
        }
        .onChange(of: composerScroll?.revision) { scrollRequest = ChatScrollRequest(destination: .latest) }
        .onChange(of: snapshot.sessionID) { scrollRequest = ChatScrollRequest(destination: .entry) }
        #else
        VStack(spacing: 0) {
            if renderingFailed {
                Text("消息暂以文字显示")
                    .phoneText(.metadata).foregroundStyle(.secondary)
                    .padding(.top, headerInset)
                    .accessibilityIdentifier("assistant.renderingFailure")
                Button("重新加载消息") { rendererReady = false; renderingFailed = false }
                    .accessibilityIdentifier("assistant.reloadRendering")
                plainTranscript
            } else {
                ZStack(alignment: .top) {
                    ChatWebSurface(
                        snapshot: snapshot, scrollRequest: scrollRequest, composerScroll: composerScroll,
                        dark: colorScheme == .dark, reduceMotion: reduceMotion,
                        scale: fontSize / Double(PhoneTextStyle.body.size),
                        headerInset: headerInset, baseBottomInset: bottomInset,
                        active: isChatVisible && scenePhase == .active,
                        failed: { renderingFailed = true }, rendered: { rendererReady = true },
                        recovering: { rendererReady = false; nativeEntryPlaced = false },
                        open: { openURL($0) }, regenerate: onRegenerate,
                        readingPosition: onReadingPosition, systemAction: onSystemAction,
                        attachment: onAttachment, attachmentAction: onAttachmentAction,
                        cancelAttachmentUpload: onCancelAttachmentUpload, retryMessage: onRetryMessage,
                        quickReply: onQuickReply, messageFeedback: onMessageFeedback,
                        choiceDecision: onChoiceDecision,
                        onReplyToMessage: onReplyToMessage,
                        onOpenWorkDetail: onOpenWorkDetail,
                        spaceStore: spaceStore,
                        loadOlder: onLoadOlder
                    )
                    .opacity(rendererReady ? 1 : 0)
                    .accessibilityHidden(!rendererReady)
                    .accessibilityIdentifier("assistant.transcript")
                    if !rendererReady { plainTranscript }
                }
            }
        }
        .background(MoMoPalette.pane)
        .phoneSoftTopEdge()
        .onChange(of: isChatSelected) { _, selected in
            if selected { scrollRequest = ChatScrollRequest(destination: .resumeTab) }
        }
        .onChange(of: composerScroll?.revision) { scrollRequest = ChatScrollRequest(destination: .latest) }
        .onChange(of: snapshot.sessionID) { renderingFailed = false; scrollRequest = ChatScrollRequest(destination: .entry) }
        .onChange(of: scenePhase) {
            if scenePhase == .active, renderingFailed { rendererReady = false; renderingFailed = false }
        }
        #endif
    }

    #if os(macOS)
    private var plainTranscript: some View {
        let typeScale = fontSize / Double(PhoneTextStyle.body.size)
        let bubbleFontSize: CGFloat = 15
        let displayMessages: ArraySlice<ChatRenderSnapshot.Message> = (renderingFailed || snapshot.focus != nil)
            ? snapshot.messages[...]
            : snapshot.messages.suffix(25)
        let markers = snapshot.nativeTimestampMarkers(for: displayMessages)
        return GeometryReader { geometry in
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if renderingFailed, snapshot.hasOlderMessages, let onLoadOlder {
                            Button(action: onLoadOlder) {
                                if snapshot.loadingOlderMessages {
                                    ProgressView().controlSize(.small)
                                } else if snapshot.olderMessagesError != nil {
                                    Text("加载更早消息失败 · 点击重试", bundle: AppLanguage.resourceBundle)
                                } else {
                                    Text("加载更早消息", bundle: AppLanguage.resourceBundle)
                                }
                            }
                            .disabled(snapshot.loadingOlderMessages)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .buttonStyle(.plain)
                        }
                        ForEach(Array(displayMessages.enumerated()), id: \.element.id) { index, message in
                            let canonicalID = message.resolvedCanonicalMessageID
                            let isReportedHidden = message.role != "user" && (
                                hiddenMessageIDs.contains(message.id)
                                || (!canonicalID.isEmpty && hiddenMessageIDs.contains(canonicalID))
                            )
                            let body = isReportedHidden
                                ? String(localized: "已报告并隐藏此内容")
                                : message.blocks.filter { $0.type == "text" }.compactMap(\.text).joined()
                            let text = body.isEmpty ? message.blocks.filter { $0.type == "attachment" }.compactMap(\.name).joined(separator: "\n") : body
                            if !text.isEmpty {
                                VStack(alignment: .leading, spacing: 0) {
                                    if let marker = markers[message.id] {
                                        Text(marker)
                                            .font(.system(size: 12 * typeScale))
                                            .foregroundStyle(MoMoPalette.muted)
                                            .frame(maxWidth: .infinity)
                                            .padding(.top, index == 0 ? 0 : 4)
                                            .padding(.bottom, 10)
                                    }
                                    if message.role == "user" {
                                        HStack {
                                            Spacer(minLength: 0)
                                            VStack(alignment: .trailing, spacing: 4) {
                                                if let reply = message.replyTo, reply.isValid {
                                                    HStack(spacing: 6) {
                                                        Capsule()
                                                            .fill(MoMoPalette.muted.opacity(0.45))
                                                            .frame(width: 2.5)
                                                        VStack(alignment: .leading, spacing: 2) {
                                                            HStack(spacing: 4) {
                                                                Image(systemName: "arrowshape.turn.up.left.fill")
                                                                    .font(.system(size: 9.5, weight: .semibold))
                                                                    .foregroundStyle(MoMoPalette.muted)
                                                                Text(reply.senderDisplayName)
                                                                    .font(.system(size: 11.5 * typeScale, weight: .semibold))
                                                                    .foregroundStyle(MoMoPalette.muted)
                                                            }
                                                            Text(reply.excerpt)
                                                                .font(.system(size: 13 * typeScale))
                                                                .foregroundStyle(MoMoPalette.ink.opacity(0.76))
                                                                .lineLimit(2)
                                                                .truncationMode(.tail)
                                                        }
                                                    }
                                                    .padding(.horizontal, 10).padding(.vertical, 7)
                                                    .background(MoMoPalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                                    .frame(maxWidth: max(0, geometry.size.width - 40) * 0.78, alignment: .trailing)
                                                }
                                                Text(text)
                                                    .font(.system(size: bubbleFontSize * typeScale))
                                                    .foregroundStyle(MoMoPalette.canvas)
                                                    .padding(.horizontal, 16).padding(.vertical, 10)
                                                    .background(MoMoPalette.ink, in: .rect(cornerRadius: 21))
                                                    .frame(maxWidth: max(0, geometry.size.width - 40) * 0.85, alignment: .trailing)
                                            }
                                        }
                                    } else if message.role == "system" {
                                        Text(text).font(.footnote).foregroundStyle(.secondary)
                                            .padding(.leading, 10).padding(.vertical, 4)
                                    } else {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text(text)
                                                .font(.system(size: bubbleFontSize * typeScale))
                                                .padding(.horizontal, 16).padding(.vertical, 10)
                                                .background(MoMoPalette.surface, in: .rect(cornerRadius: 21))
                                                .frame(maxWidth: max(0, geometry.size.width - 40) * 0.85, alignment: .leading)
                                            if let ref = message.workRef, ref.isValid, let onOpenWorkDetail {
                                                let trimmedTitle = ref.title.trimmingCharacters(in: .whitespacesAndNewlines)
                                                let displayTitle = trimmedTitle.isEmpty ? String(localized: "子任务详情", bundle: AppLanguage.resourceBundle) : trimmedTitle
                                                let detailLabel = String(localized: "查看详情", bundle: AppLanguage.resourceBundle)
                                                Button { onOpenWorkDetail(ref.id) } label: {
                                                    HStack(spacing: 5) {
                                                        Text(displayTitle).lineLimit(1).truncationMode(.tail)
                                                        Image(systemName: "chevron.right").font(.system(size: 9.5, weight: .semibold)).opacity(0.6)
                                                    }
                                                    .font(.system(size: 12.5 * typeScale))
                                                    .foregroundStyle(MoMoPalette.muted)
                                                    .padding(.leading, 4).padding(.vertical, 4)
                                                }
                                                .buttonStyle(.plain)
                                                .accessibilityLabel("\(displayTitle)，\(detailLabel)")
                                            }
                                        }
                                    }
                                }.id(message.id)
                            }
                        }
                        Color.clear.frame(height: 1).id("composer-bottom")
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 20 + (renderingFailed ? 0 : headerInset))
                }
                .scrollBounceBehavior(.always, axes: .vertical)
                .overlay(alignment: .top) {
                    if !renderingFailed, headerInset > 0 {
                        LinearGradient(colors: [MoMoPalette.pane, MoMoPalette.pane.opacity(0)],
                                       startPoint: .top, endPoint: .bottom)
                            .frame(height: 20)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityIdentifier("assistant.nativeTranscript")
                .onChange(of: scrollRequest, initial: true) {
                    if scrollRequest.destination != .resumeTab { nativeEntryPlaced = false }
                    placeNativeChat(reader)
                }
                .onChange(of: snapshot.firstUnreadMessageID) { placeNativeChat(reader) }
                .onChange(of: snapshot.chatEntryReady) { placeNativeChat(reader) }
                .simultaneousGesture(DragGesture().onChanged { _ in nativeEntryPlaced = true })
                .onChange(of: snapshot.focus, initial: true) { _, _ in focusNativeMessage(reader) }
                .onChange(of: snapshot.messages.count) { _, _ in focusNativeMessage(reader) }
            }
        }
    }

    private func placeNativeChat(_ reader: ScrollViewProxy) {
        guard !nativeEntryPlaced, isChatVisible, snapshot.focus == nil else { return }
        if scrollRequest.destination != .latest,
           let position = snapshot.readingPosition, !position.following, let anchor = position.anchorID,
           let message = snapshot.messages.first(where: { ($0.role == "assistant" ? "\($0.id):reply" : $0.id) == anchor }) {
            reader.scrollTo(message.id, anchor: .top)
            nativeEntryPlaced = true
        } else if scrollRequest.destination != .latest, let id = snapshot.firstUnreadMessageID {
            reader.scrollTo(id, anchor: .top)
            nativeEntryPlaced = true
        } else {
            reader.scrollTo("composer-bottom", anchor: .bottom)
            nativeEntryPlaced = scrollRequest.destination == .latest || snapshot.chatEntryReady
        }
    }

    private func focusNativeMessage(_ reader: ScrollViewProxy) {
        guard let focus = snapshot.focus, focus.requestID != nativeFocusedRequest,
              snapshot.messages.contains(where: { $0.id == focus.messageID }) else { return }
        reader.scrollTo(focus.messageID, anchor: .top)
        nativeFocusedRequest = focus.requestID
    }
    #endif
}

// MARK: - macOS Desktop WKWebView Surface

#if os(macOS)
@MainActor fileprivate final class ChatWKWebView: WKWebView {
    weak var chatCoordinator: ChatWebCoordinator?

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        chatCoordinator?.configureMacContextMenu(menu, with: event, in: self)
    }
}

@MainActor fileprivate enum WarmChatWebPool {
    struct Entry {
        let web: ChatWKWebView
        let resourceDirectory: URL
        let documentID: UUID
        let sent: ChatRenderPayload?
        let sentScroll: ChatScrollRequest?
        let didRender: Bool
    }
    static var entry: Entry?
    static func take() -> Entry? {
        defer { entry = nil }
        return entry
    }
}

struct ChatBubbleRegion: Sendable {
    struct CodeBlock: Sendable {
        let docRect: CGRect
        let viewportRect: CGRect
        let text: String
    }
    let id: String
    let messageID: String
    let canonicalMessageID: String
    let isUser: Bool
    var spinePos: String = "single"
    let docRect: CGRect
    let viewportRect: CGRect
    let copyText: String
    let codeBlocks: [CodeBlock]
}

fileprivate struct PressedBubbleState: Sendable {
    let hit: Bool
    let id: String
    let messageID: String
    let canonicalMessageID: String
    let isUser: Bool
    let copyText: String
    let codeText: String
    let timestamp: ContinuousClock.Instant
}

private struct ChatWebSurface: NSViewRepresentable {
    static var hasWarmRenderedView: Bool {
        MainActor.assumeIsolated { WarmChatWebPool.entry?.didRender == true }
    }

    let snapshot: ChatRenderSnapshot
    let scrollRequest: ChatScrollRequest
    let composerScroll: ComposerScroll?
    let dark: Bool
    let reduceMotion: Bool
    let scale: Double
    let headerInset: CGFloat
    let baseBottomInset: CGFloat
    let active: Bool
    let failed: () -> Void
    let rendered: () -> Void
    let recovering: () -> Void
    let open: (URL) -> Void
    let regenerate: (String) -> Void
    let readingPosition: (ChatReadingPosition) -> Void
    let systemAction: (UUID) -> Void
    let attachment: (UUID) -> Void
    let attachmentAction: ((UUID, ChatAttachmentAction) -> Void)?
    let cancelAttachmentUpload: (UUID) -> Void
    let retryMessage: (UUID) -> Void
    let quickReply: (String) -> Void
    let messageFeedback: (String, String?) -> Void
    let choiceDecision: (ChatChoiceDecisionRequest) -> Void
    let onReplyToMessage: ((ChatReplyReference, Bool) -> Void)?
    let onOpenWorkDetail: ((String) -> Void)?
    let spaceStore: SpaceStore?
    let loadOlder: (() -> Void)?

    private func syncCallbacks(_ coordinator: ChatWebCoordinator) {
        coordinator.failed = failed
        coordinator.rendered = rendered
        coordinator.recovering = recovering
        coordinator.open = open
        coordinator.regenerate = regenerate
        coordinator.readingPosition = readingPosition
        coordinator.systemAction = systemAction
        coordinator.attachment = attachment
        coordinator.attachmentAction = attachmentAction
        coordinator.cancelAttachmentUpload = cancelAttachmentUpload
        coordinator.retryMessage = retryMessage
        coordinator.quickReply = quickReply
        coordinator.onMessageFeedback = messageFeedback
        coordinator.onChoiceDecision = choiceDecision
        coordinator.onReplyToMessage = onReplyToMessage
        coordinator.onOpenWorkDetail = onOpenWorkDetail
        coordinator.spaceStore = spaceStore
        coordinator.onLoadOlder = loadOlder
        coordinator.setBaseBottomInset(baseBottomInset)
        if let composerScroll {
            coordinator.setKeyboardBottomInset(composerScroll.bottomInset)
            composerScroll.onBottomInsetChange = { [weak coordinator] in coordinator?.setKeyboardBottomInset($0) }
            composerScroll.onAnimatedJumpToBottom = { [weak coordinator] in coordinator?.jumpToBottomAnimated() }
        }
    }

    func makeCoordinator() -> ChatWebCoordinator {
        let coordinator = ChatWebCoordinator(failed: failed, open: open, regenerate: regenerate, readingPosition: readingPosition, systemAction: systemAction)
        syncCallbacks(coordinator)
        coordinator.setActive(active)
        return coordinator
    }

    func makeNSView(context: Context) -> WKWebView {
        if let warm = WarmChatWebPool.take() {
            warm.web.configuration.userContentController.removeScriptMessageHandler(forName: "chat")
            warm.web.configuration.userContentController.add(context.coordinator, name: "chat")
            warm.web.chatCoordinator = context.coordinator
            warm.web.unregisterDraggedTypes()
            configureBackground(warm.web, coordinator: context.coordinator)
            warm.web.navigationDelegate = context.coordinator
            context.coordinator.adoptWarm(warm)
            return warm.web
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isFraudulentWebsiteWarningEnabled = false
        configuration.userContentController.add(context.coordinator, name: "chat")
        let web = ChatWKWebView(frame: .zero, configuration: configuration)
        web.chatCoordinator = context.coordinator
        web.unregisterDraggedTypes()
        configureBackground(web, coordinator: context.coordinator)
        web.navigationDelegate = context.coordinator
        context.coordinator.webView = web
        if let url = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Web") {
            context.coordinator.resourceDirectory = url.deletingLastPathComponent()
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            Task { @MainActor in failed() }
        }
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {
        if context.coordinator.lastAppliedDark != dark {
            configureBackground(web, coordinator: context.coordinator)
        }
        syncCallbacks(context.coordinator)
        if !active { context.coordinator.setActive(false) }
        let appearance = ChatRenderPayload.Appearance(dark: dark, reduceMotion: reduceMotion, scale: scale, headerInset: headerInset)
        context.coordinator.update(.init(snapshot: snapshot, appearance: appearance), scrollRequest: scrollRequest)
        if active { context.coordinator.setActive(true) }
    }

    private func configureBackground(_ web: WKWebView, coordinator: ChatWebCoordinator? = nil) {
        coordinator?.lastAppliedDark = dark
        web.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        web.underPageBackgroundColor = dark
            ? NSColor(srgbRed: 23.0 / 255.0, green: 23.0 / 255.0, blue: 25.0 / 255.0, alpha: 1)
            : .white
    }

    static func dismantleNSView(_ web: WKWebView, coordinator: ChatWebCoordinator) {
        coordinator.setActive(false)
        if WarmChatWebPool.entry == nil, let chatWeb = web as? ChatWKWebView, let warm = coordinator.exportWarmState(for: chatWeb) {
            chatWeb.chatCoordinator = nil
            coordinator.webView = nil
            web.navigationDelegate = nil
            web.configuration.userContentController.removeScriptMessageHandler(forName: "chat")
            WarmChatWebPool.entry = warm
            return
        }
        coordinator.webView = nil
        web.navigationDelegate = nil
        web.configuration.userContentController.removeScriptMessageHandler(forName: "chat")
        web.stopLoading()
    }
}

struct ChatRenderPayload: Encodable, Equatable, Sendable {
    struct Appearance: Encodable, Equatable, Sendable {
        let dark: Bool
        let reduceMotion: Bool
        let scale: Double
        var headerInset: CGFloat = 0
        let desktopHeader = true
    }
    let snapshot: ChatRenderSnapshot
    let appearance: Appearance

    func isSameSessionRenderEquivalent(to other: ChatRenderPayload) -> Bool {
        appearance == other.appearance && snapshot.isSameSessionRenderEquivalent(to: other.snapshot)
    }

    nonisolated func encode(to encoder: any Encoder) throws {
        try snapshot.encode(to: encoder)
        var container = encoder.container(keyedBy: Keys.self)
        try container.encode(appearance, forKey: .appearance)
    }
    private enum Keys: String, CodingKey { case appearance }
}

@MainActor
final class ChatWebCoordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    weak var webView: WKWebView?
    var resourceDirectory: URL?
    var failed: () -> Void
    var open: (URL) -> Void
    var regenerate: (String) -> Void
    var readingPosition: (ChatReadingPosition) -> Void
    var systemAction: (UUID) -> Void
    var attachment: (UUID) -> Void = { _ in }
    var attachmentAction: ((UUID, ChatAttachmentAction) -> Void)? = nil
    var cancelAttachmentUpload: (UUID) -> Void = { _ in }
    var retryMessage: (UUID) -> Void = { _ in }
    var quickReply: (String) -> Void = { _ in }
    var onMessageFeedback: (String, String?) -> Void = { _, _ in }
    var onChoiceDecision: (ChatChoiceDecisionRequest) -> Void = { _ in }
    var onReplyToMessage: ((ChatReplyReference, Bool) -> Void)? = nil
    var onOpenWorkDetail: ((String) -> Void)? = nil
    var spaceStore: SpaceStore? = nil
    var onLoadOlder: (() -> Void)? = nil
    fileprivate var pendingMacStarTarget: (itemID: String, messageID: String, content: String, source: SpaceItemSource)?
    var rendered: () -> Void = {}
    var recovering: () -> Void = {}
    var bubbleRegions: [ChatBubbleRegion] = []
    fileprivate var pressedBubble: PressedBubbleState?
    fileprivate var pendingMacCopyText: String?
    fileprivate var pendingMacCodeText: String?
    fileprivate var pendingMacFeedbackMessageID: String?
    fileprivate var pendingMacReplyTarget: ChatReplyReference?
    fileprivate var lastAppliedDark: Bool?
    private var active = true
    private var needsReload = false
    private var reloads = 0
    private var documentID = UUID()
    private var recoveryNavigation: WKNavigation?
    private let logger = Logger(subsystem: "com.momoagent.chat", category: "renderer")
    private var didRender = false
    private var ready = false
    private var pending: ChatRenderPayload?
    private var sent: ChatRenderPayload?
    private var sending = false
    private var pendingScroll: ChatScrollRequest?
    private var sentScroll: ChatScrollRequest?
    private var baseBottomInset: CGFloat = 0
    private var keyboardBottomInset: CGFloat = 0
    private var bottomInset: CGFloat { baseBottomInset + keyboardBottomInset }
    private var sentBottomInset: CGFloat = 0
    private var lastFlushTime: ContinuousClock.Instant?
    private var coalescedFlushTask: Task<Void, Never>?

    init(failed: @escaping () -> Void, open: @escaping (URL) -> Void, regenerate: @escaping (String) -> Void = { _ in },
         readingPosition: @escaping (ChatReadingPosition) -> Void = { _ in }, systemAction: @escaping (UUID) -> Void = { _ in }) {
        self.failed = failed; self.open = open; self.regenerate = regenerate
        self.readingPosition = readingPosition
        self.systemAction = systemAction
    }

    func update(_ payload: ChatRenderPayload, scrollRequest: ChatScrollRequest? = nil) {
        pending = payload; pendingScroll = scrollRequest
        scheduleFlush()
    }

    fileprivate func adoptWarm(_ warm: WarmChatWebPool.Entry) {
        self.webView = warm.web
        self.resourceDirectory = warm.resourceDirectory
        self.documentID = warm.documentID
        self.ready = true
        self.needsReload = false
        self.sent = warm.sent
        self.sentScroll = warm.sentScroll
        self.didRender = warm.didRender
        if warm.didRender { self.rendered() }
    }

    fileprivate func exportWarmState(for web: ChatWKWebView) -> WarmChatWebPool.Entry? {
        guard ready, !needsReload, !sending, let resourceDirectory else { return nil }
        return WarmChatWebPool.Entry(web: web, resourceDirectory: resourceDirectory, documentID: documentID,
                                     sent: sent, sentScroll: sentScroll, didRender: didRender)
    }

    func setBaseBottomInset(_ inset: CGFloat) {
        let clamped = max(0, inset.rounded())
        guard abs(baseBottomInset - clamped) > 0.5 else { return }
        baseBottomInset = clamped
        applyBottomInsetIfNeeded()
    }

    func setKeyboardBottomInset(_ inset: CGFloat) {
        let clamped = max(0, inset.rounded())
        guard abs(keyboardBottomInset - clamped) > 0.5 else { return }
        keyboardBottomInset = clamped
        applyBottomInsetIfNeeded()
    }

    func jumpToBottomAnimated() {
        guard ready, let webView else { return }
        webView.callAsyncJavaScript(
            "if (window.MoMoChat?.jumpToBottom) window.MoMoChat.jumpToBottom(); else if (window.MoMoChat?.scrollToBottom) window.MoMoChat.scrollToBottom(true);",
            arguments: [:], in: nil, in: .page, completionHandler: nil
        )
    }

    private func applyBottomInsetIfNeeded() {
        guard active, ready, let webView, abs(bottomInset - sentBottomInset) > 0.5 else { return }
        let target = bottomInset
        sentBottomInset = target
        webView.callAsyncJavaScript(
            "if (window.MoMoChat?.setBottomInset) window.MoMoChat.setBottomInset(px);",
            arguments: ["px": Double(target)], in: nil, in: .page, completionHandler: nil
        )
    }

    func setActive(_ value: Bool) {
        let resumed = value && !active
        let suspended = !value && active
        active = value
        if !value {
            coalescedFlushTask?.cancel(); coalescedFlushTask = nil
            if suspended, ready {
                webView?.callAsyncJavaScript(
                    "if (window.MoMoChat?.setSuspended) window.MoMoChat.setSuspended(true);",
                    arguments: [:], in: nil, in: .page, completionHandler: nil
                )
            }
        }
        if resumed {
            reloads = 0
            if needsReload {
                reloadDocument()
            } else {
                if ready {
                    webView?.callAsyncJavaScript(
                        "if (window.MoMoChat?.setSuspended) window.MoMoChat.setSuspended(false);",
                        arguments: [:], in: nil, in: .page, completionHandler: nil
                    )
                    applyBottomInsetIfNeeded()
                }
                flush()
            }
        }
    }

    private func recover(from error: Error) {
        guard webView != nil else { return }
        let error = error as NSError
        if error.domain == NSURLErrorDomain && error.code == URLError.cancelled.rawValue { return }
        logger.error("Render interruption: domain=\(error.domain, privacy: .public) code=\(error.code) active=\(self.active)")
        coalescedFlushTask?.cancel(); coalescedFlushTask = nil
        documentID = UUID(); ready = false; sending = false; needsReload = true
        recovering()
        guard active else { return }
        if reloads < 1 { reloadDocument() } else { failed() }
    }

    private func reloadDocument() {
        guard let webView, let resourceDirectory else { failed(); return }
        coalescedFlushTask?.cancel(); coalescedFlushTask = nil
        reloads += 1; needsReload = false; ready = false; sending = false
        documentID = UUID(); sent = nil; sentScroll = nil; sentBottomInset = 0; didRender = false; lastFlushTime = nil
        recoveryNavigation = webView.loadFileURL(resourceDirectory.appendingPathComponent("index.html"), allowingReadAccessTo: resourceDirectory)
    }

    private static func streamingTailPatch(from previous: ChatRenderPayload, to next: ChatRenderPayload) -> ChatRenderSnapshot.Message? {
        guard previous.appearance == next.appearance,
              previous.snapshot.sessionID == next.snapshot.sessionID,
              previous.snapshot.locale == next.snapshot.locale,
              previous.snapshot.focus == nil, next.snapshot.focus == nil,
              previous.snapshot.busy == next.snapshot.busy,
              previous.snapshot.stopped == next.snapshot.stopped,
              previous.snapshot.canRegenerate == next.snapshot.canRegenerate,
              previous.snapshot.contextState == next.snapshot.contextState,
              previous.snapshot.waitingForReply == next.snapshot.waitingForReply,
              previous.snapshot.firstUnreadMessageID == next.snapshot.firstUnreadMessageID,
              previous.snapshot.chatEntryReady == next.snapshot.chatEntryReady,
              previous.snapshot.hasOlderMessages == next.snapshot.hasOlderMessages,
              previous.snapshot.loadingOlderMessages == next.snapshot.loadingOlderMessages,
              previous.snapshot.olderMessagesError == next.snapshot.olderMessagesError,
              previous.snapshot.messageFeedback == next.snapshot.messageFeedback,
              previous.snapshot.choiceStates == next.snapshot.choiceStates,
              previous.snapshot.chatFeedbackSupported == next.snapshot.chatFeedbackSupported,
              previous.snapshot.feedbackSyncEpoch == next.snapshot.feedbackSyncEpoch,
              previous.snapshot.messages.count == next.snapshot.messages.count,
              let prevLast = previous.snapshot.messages.last,
              let nextLast = next.snapshot.messages.last,
              prevLast.state == "streaming", nextLast.state == "streaming",
              prevLast.role == "assistant", nextLast.role == "assistant",
              prevLast.turnID == nextLast.turnID,
              previous.snapshot.messages.dropLast() == next.snapshot.messages.dropLast()
        else { return nil }
        return prevLast == nextLast ? nil : nextLast
    }

    private func scheduleFlush() {
        guard active, ready, !sending, let payload = pending else { return }
        if let sent, pendingScroll == sentScroll, payload.isSameSessionRenderEquivalent(to: sent) {
            self.sent = payload
            return
        }
        guard payload != sent || pendingScroll != sentScroll else { return }
        if let sent, pendingScroll == sentScroll, payload.appearance == sent.appearance,
           payload.snapshot.sessionID == sent.snapshot.sessionID,
           payload.snapshot.messages.count == sent.snapshot.messages.count,
           payload.snapshot.messages.last?.state == "streaming",
           sent.snapshot.messages.last?.state == "streaming",
           let last = lastFlushTime {
            let elapsed = last.duration(to: .now)
            if elapsed < .milliseconds(16) {
                guard coalescedFlushTask == nil else { return }
                let delay = Duration.milliseconds(16) - elapsed
                coalescedFlushTask = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: delay) } catch { return }
                    guard let self else { return }
                    self.coalescedFlushTask = nil
                    self.flush()
                }
                return
            }
        }
        flush()
    }

    private func flush() {
        coalescedFlushTask?.cancel(); coalescedFlushTask = nil
        guard active, ready, !sending, let webView, let payload = pending else { return }
        if let sent, pendingScroll == sentScroll, payload.isSameSessionRenderEquivalent(to: sent) {
            self.sent = payload
            return
        }
        guard payload != sent || pendingScroll != sentScroll else { return }
        let scroll = pendingScroll
        let requestChanged = scroll != sentScroll
        let payloadRenderChanged = sent.map { !payload.isSameSessionRenderEquivalent(to: $0) } ?? true
        let tailPatch: ChatRenderSnapshot.Message? = (!requestChanged && payloadRenderChanged && didRender && sent != nil)
            ? Self.streamingTailPatch(from: sent!, to: payload)
            : nil
        let needsFullPayload = (tailPatch == nil && payloadRenderChanged)
        let document = documentID
        sending = true
        lastFlushTime = .now

        func sendToWeb(tailJSON: Any, payloadJSON: Any) {
            guard self.webView === webView, document == self.documentID else { self.sending = false; return }
            let script = "if (tailJSON) MoMoChat.patchTailMessage(JSON.parse(tailJSON)); else if (payloadJSON) MoMoChat.render(JSON.parse(payloadJSON)); if (openChat) MoMoChat.openChat(); if (latest) MoMoChat.scrollToBottom();"
            webView.callAsyncJavaScript(script, arguments: [
                "tailJSON": tailJSON, "payloadJSON": payloadJSON,
                "openChat": requestChanged && (scroll?.destination == .entry || scroll?.destination == .resumeTab),
                "latest": requestChanged && scroll?.destination == .latest && payload.snapshot.focus == nil
            ], in: nil, in: .page) { [weak self] result in
                guard let self, self.webView === webView, document == self.documentID else { return }
                self.sending = false
                switch result {
                case .success:
                    self.reloads = 0
                    self.sent = payload
                    self.sentScroll = scroll
                    if !self.didRender, !payload.snapshot.messages.isEmpty,
                       payload.snapshot.sessionID == self.pending?.snapshot.sessionID {
                        self.didRender = true; self.rendered()
                    }
                    self.scheduleFlush()
                case .failure(let error): self.recover(from: error)
                }
            }
        }

        if needsFullPayload && payload.snapshot.messages.count > 20 {
            Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    let encoded = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
                    await MainActor.run { sendToWeb(tailJSON: NSNull(), payloadJSON: encoded) }
                } catch {
                    await MainActor.run { self?.sending = false; self?.recover(from: error) }
                }
            }
        } else {
            do {
                let tailJSON: Any = try tailPatch.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) } ?? NSNull()
                let payloadJSON: Any = needsFullPayload ? String(decoding: try JSONEncoder().encode(payload), as: UTF8.self) : NSNull()
                sendToWeb(tailJSON: tailJSON, payloadJSON: payloadJSON)
            } catch {
                sending = false; recover(from: error)
            }
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.webView === webView, message.frameInfo.isMainFrame, let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "ready": ready = true; applyBottomInsetIfNeeded(); flush()
        case "retryMessage":
            if let value = body["value"] as? [String: String], let raw = value["turnID"], let id = UUID(uuidString: raw),
               let snapshot = pending?.snapshot ?? sent?.snapshot, value["sessionID"] == snapshot.sessionID,
               snapshot.messages.contains(where: { $0.role == "user" && $0.turnID == raw && $0.delivery == "failed" }) {
                retryMessage(id)
            }
        case "cancelAttachmentUpload":
            if let value = body["value"] as? [String: String], let raw = value["attachmentID"], let id = UUID(uuidString: raw),
               let snapshot = pending?.snapshot ?? sent?.snapshot, value["sessionID"] == snapshot.sessionID,
               snapshot.messages.flatMap(\.blocks).contains(where: { $0.type == "attachment" && $0.attachmentID == raw && $0.uploadState == "uploading" }) {
                cancelAttachmentUpload(id)
            }
        case "regenerate":
            if let value = body["value"] as? [String: String] { requestRegeneration(value) }
        case "attachment":
            if let value = body["value"] as? [String: String], let raw = value["attachmentID"], let id = UUID(uuidString: raw),
               let snapshot = pending?.snapshot ?? sent?.snapshot, value["sessionID"] == snapshot.sessionID,
               snapshot.messages.flatMap(\.blocks).contains(where: { $0.type == "attachment" && $0.attachmentID == raw }) {
                let action = value["action"].flatMap(ChatAttachmentAction.init(rawValue:)) ?? .preview
                if let attachmentAction {
                    attachmentAction(id, action)
                } else {
                    attachment(id)
                }
            }
        case "systemAction":
            if let value = body["value"] as? [String: String], let raw = value["actionID"], let id = UUID(uuidString: raw),
               let snapshot = pending?.snapshot, value["sessionID"] == snapshot.sessionID,
               snapshot.messages.flatMap(\.blocks).contains(where: { block in
                   guard let output = block.tool?.output, let data = output.data(using: .utf8),
                         let receipt = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
                   return (receipt["actionID"] as? String).flatMap(UUID.init(uuidString:)) == id
               }) { systemAction(id) }
        case "readingPosition":
            if let value = body["value"] as? [String: Any] { receiveReadingPosition(value) }
        case "bubbleRegions":
            if let list = body["value"] as? [[String: Any]] { receiveBubbleRegions(list) }
        case "pressedBubble":
            if let dict = body["value"] as? [String: Any] { receivePressedBubble(dict) }
        case "copy":
            if let text = body["value"] as? String { Self.copyTextToPasteboard(text) }
        case "quickReply":
            if let value = body["value"] as? [String: String],
               let rawText = value["text"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawText.isEmpty, rawText.utf8.count <= 16_384,
               let snapshot = pending?.snapshot ?? sent?.snapshot,
               value["sessionID"] == snapshot.sessionID {
                quickReply(rawText)
            }
        case "messageFeedback":
            if let value = body["value"] as? [String: Any],
               let sessionID = value["sessionID"] as? String,
               let messageID = value["messageID"] as? String, !messageID.isEmpty,
               let snapshot = pending?.snapshot ?? sent?.snapshot,
               sessionID == snapshot.sessionID,
               snapshot.messages.contains(where: { $0.id == messageID && $0.role == "assistant" && $0.state == "complete" }) {
                let rawReaction = (value["reaction"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let rawReaction, !rawReaction.isEmpty {
                    guard let normalized = ChatMessageReaction.normalize(rawReaction) else { break }
                    onMessageFeedback(messageID, normalized)
                } else {
                    onMessageFeedback(messageID, nil)
                }
            }
        case "replyToMessage":
            if let value = body["value"] as? [String: Any],
               let sessionID = value["sessionID"] as? String,
               let rawMessageID = value["messageID"] as? String,
               let rawText = value["text"] as? String,
               let snapshot = pending?.snapshot ?? sent?.snapshot,
               sessionID == snapshot.sessionID,
               let targetMsg = snapshot.messages.first(where: {
                   ChatReplyReference.matchesMessageID($0.resolvedCanonicalMessageID, target: rawMessageID)
                       || ChatReplyReference.matchesMessageID($0.id, target: rawMessageID)
               }),
               targetMsg.canReply {
                let role = ChatReplyReference.Role(rawRole: targetMsg.role)
                let ref = ChatReplyReference(messageID: targetMsg.resolvedCanonicalMessageID, role: role, excerpt: rawText)
                if ref.isValid {
                    onReplyToMessage?(ref, true)
                }
            }
        case "choiceDecision":
            if let value = body["value"] as? [String: Any],
               let sessionID = value["sessionID"] as? String,
               let messageID = value["messageID"] as? String,
               let cardKey = value["cardKey"] as? String,
               let disposition = value["disposition"] as? String,
               !messageID.isEmpty, !cardKey.isEmpty,
               ["proceed", "decline", "defer"].contains(disposition),
               let snapshot = pending?.snapshot ?? sent?.snapshot,
               sessionID == snapshot.sessionID,
               snapshot.messages.contains(where: { $0.id == messageID && $0.role == "assistant" }) {
                onChoiceDecision(ChatChoiceDecisionRequest(
                    messageID: messageID, cardKey: cardKey,
                    cardID: (value["cardID"] as? String) ?? "",
                    cardKind: (value["cardKind"] as? String) ?? "choice",
                    cardTopic: (value["cardTopic"] as? String) ?? "",
                    cardTitle: (value["cardTitle"] as? String) ?? "",
                    disposition: disposition,
                    selectedOptionIDs: (value["selectedOptionIDs"] as? [String]) ?? [],
                    selectedLabels: (value["selectedLabels"] as? [String]) ?? [],
                    unselectedLabels: (value["unselectedLabels"] as? [String]) ?? [],
                    replyText: (value["replyText"] as? String) ?? "",
                    reason: (value["reason"] as? String) ?? "",
                    sendReply: (value["sendReply"] as? Bool) ?? (disposition == "proceed"),
                    updateReason: (value["updateReason"] as? Bool) ?? false
                ))
            }
        case "openWorkDetail":
            if let value = body["value"] as? [String: Any],
               let sessionID = value["sessionID"] as? String,
               let workID = (value["workID"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !workID.isEmpty,
               let snapshot = pending?.snapshot ?? sent?.snapshot,
               sessionID == snapshot.sessionID,
               snapshot.messages.contains(where: { $0.workRef?.id == workID }) {
                onOpenWorkDetail?(workID)
            }
        case "loadOlder":
            if let value = body["value"] as? [String: Any],
               let snapshot = pending?.snapshot ?? sent?.snapshot,
               value["sessionID"] as? String == snapshot.sessionID {
                onLoadOlder?()
            }
        case "link":
            if let text = body["value"] as? String, let url = URL(string: text) {
                switch url.scheme?.lowercased() {
                case "https", "http": if url.host != nil { open(url) }
                case "momoagent": if url.host == "source" || url.host == "memory" || url.host == "work" { open(url) }
                default: break
                }
            }
        default: break
        }
    }

    func receiveReadingPosition(_ value: [String: Any]) {
        guard active, let rawID = value["sessionID"] as? String, let id = UUID(uuidString: rawID),
              let snapshot = [pending?.snapshot, sent?.snapshot].compactMap({ $0 }).first(where: { $0.sessionID == rawID }),
              let following = value["following"] as? Bool,
              let top = value["top"] as? Double, let offset = value["anchorOffset"] as? Double else { return }
        let anchorID = value["anchorID"] as? String
        let visibleIDs = Set(snapshot.messages.map { $0.role == "assistant" ? "\($0.id):reply" : $0.id })
        if let anchorID, !visibleIDs.contains(anchorID) { return }
        var position = ChatReadingPosition(sessionID: id, following: following, top: top, anchorID: anchorID, anchorOffset: offset)
        let shown = value["visibleMessageIDs"] as? [String] ?? []
        let known = Set(snapshot.messages.map(\.id))
        guard shown.count <= 500, shown.allSatisfy({ known.contains($0) }) else { return }
        position.visibleMessageIDs = shown
        guard position.isValid else { return }
        readingPosition(position)
    }

    func requestRegeneration(_ value: [String: String]) {
        guard let snapshot = pending?.snapshot, !snapshot.busy,
              value["sessionID"] == snapshot.sessionID, let id = value["messageID"],
              snapshot.messages.contains(where: { $0.id == id && $0.role == "assistant" && $0.state != "streaming" }) else { return }
        regenerate(id)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        let url = navigationAction.request.url
        let localDocument = url?.isFileURL == true && url?.deletingLastPathComponent() == resourceDirectory
        let isSandboxedSrcdocSubframe = navigationAction.targetFrame?.isMainFrame == false
            && url?.absoluteString == "about:srcdoc"
            && navigationAction.navigationType == .other
        decisionHandler(((localDocument && navigationAction.navigationType == .other) || isSandboxedSrcdocSubframe) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        if let recoveryNavigation, let navigation, navigation !== recoveryNavigation { return }
        recover(from: error)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        if let recoveryNavigation, let navigation, navigation !== recoveryNavigation { return }
        recover(from: error)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { recover(from: WKError(.webContentProcessTerminated)) }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let recoveryNavigation, let navigation, navigation !== recoveryNavigation { return }
        let document = documentID
        webView.evaluateJavaScript("typeof window.MoMoChat === 'object'", completionHandler: { [weak self] value, error in
            guard let self, self.webView === webView, self.documentID == document else { return }
            if error != nil || value as? Bool != true { recover(from: error ?? WKError(.javaScriptExceptionOccurred)) }
        })
    }

    private struct ReactionMenuOption {
        let reaction: ChatMessageReaction
        let title: String
        let symbol: String
    }

    private static func reactionMenuOptions() -> [ReactionMenuOption] {
        [
            .init(reaction: .thumbsUp, title: String(localized: "赞成", bundle: AppLanguage.resourceBundle), symbol: "hand.thumbsup"),
            .init(reaction: .heart, title: String(localized: "喜欢", bundle: AppLanguage.resourceBundle), symbol: "heart"),
            .init(reaction: .thumbsDown, title: String(localized: "不太对", bundle: AppLanguage.resourceBundle), symbol: "hand.thumbsdown"),
            .init(reaction: .spark, title: String(localized: "有启发", bundle: AppLanguage.resourceBundle), symbol: "sparkles"),
            .init(reaction: .smile, title: String(localized: "开心", bundle: AppLanguage.resourceBundle), symbol: "face.smiling"),
        ]
    }

    private static func canFeedback(messageID: String, isUser: Bool, in snapshot: ChatRenderSnapshot?) -> Bool {
        guard !isUser, !messageID.isEmpty, snapshot?.chatFeedbackSupported != false else { return false }
        guard !messageID.hasPrefix("outgoing-"), !messageID.hasPrefix("local-"), !messageID.hasSuffix(":streaming") else { return false }
        return snapshot?.messages.contains(where: { $0.id == messageID && $0.role == "assistant" && $0.state == "complete" }) == true
    }

    static func copyTextToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func receiveBubbleRegions(_ raw: [[String: Any]]) {
        func rect(_ dict: [String: Any], xKey: String, yKey: String) -> CGRect? {
            guard let x = dict[xKey] as? Double, let y = dict[yKey] as? Double,
                  let w = dict["width"] as? Double, let h = dict["height"] as? Double, w > 0, h > 0 else { return nil }
            return CGRect(x: x, y: y, width: w, height: h)
        }
        bubbleRegions = raw.compactMap { item in
            guard let id = item["id"] as? String, !id.isEmpty,
                  let copyText = item["copyText"] as? String, !copyText.isEmpty,
                  let docRect = rect(item, xKey: "x", yKey: "y"),
                  let vpRect = rect(item, xKey: "vpX", yKey: "vpY") else { return nil }
            let codeBlocks: [ChatBubbleRegion.CodeBlock] = ((item["codeBlocks"] as? [[String: Any]]) ?? []).compactMap { cb in
                guard let text = cb["text"] as? String, !text.isEmpty,
                      let cDoc = rect(cb, xKey: "x", yKey: "y"),
                      let cVp = rect(cb, xKey: "vpX", yKey: "vpY") else { return nil }
                return .init(docRect: cDoc, viewportRect: cVp, text: text)
            }
            let msgID = (item["messageID"] as? String) ?? ""
            let canonicalID = (item["canonicalMessageID"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? ChatReplyReference.canonicalMessageID(msgID)
            return ChatBubbleRegion(id: id, messageID: msgID, canonicalMessageID: canonicalID,
                                    isUser: (item["isUser"] as? Bool) ?? false, spinePos: (item["pos"] as? String) ?? "single",
                                    docRect: docRect, viewportRect: vpRect, copyText: copyText, codeBlocks: codeBlocks)
        }
    }

    private func receivePressedBubble(_ dict: [String: Any]) {
        let msgID = (dict["messageID"] as? String) ?? ""
        let canonicalID = (dict["canonicalMessageID"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? ChatReplyReference.canonicalMessageID(msgID)
        pressedBubble = PressedBubbleState(
            hit: (dict["hit"] as? Bool) ?? false,
            id: (dict["id"] as? String) ?? "",
            messageID: msgID,
            canonicalMessageID: canonicalID,
            isUser: (dict["isUser"] as? Bool) ?? false,
            copyText: (dict["copyText"] as? String) ?? "",
            codeText: (dict["codeText"] as? String) ?? "",
            timestamp: .now
        )
    }

    fileprivate func configureMacContextMenu(_ menu: NSMenu, with event: NSEvent, in webView: WKWebView) {
        menu.items.removeAll { item in
            guard let raw = item.identifier?.rawValue else { return false }
            return raw.contains("Reload") || raw.contains("GoBack") || raw.contains("GoForward") || raw.contains("OpenLink") || raw.contains("Download")
        }
        let hasNativeSelectionCopy = menu.items.contains { $0.identifier?.rawValue == "WKMenuItemIdentifierCopy" }
        let local = webView.convert(event.locationInWindow, from: nil)
        let vpPoint = CGPoint(x: local.x, y: webView.isFlipped ? local.y : webView.bounds.height - local.y)

        var copyText: String? = nil
        var codeText: String? = nil
        var hitMessageID = ""
        var hitCanonicalID = ""
        var hitIsUser = true
        if let pressed = pressedBubble, pressed.timestamp.duration(to: .now) < .milliseconds(700), pressed.hit, !pressed.copyText.isEmpty {
            copyText = pressed.copyText
            codeText = pressed.codeText.isEmpty ? nil : pressed.codeText
            hitMessageID = pressed.messageID
            hitCanonicalID = pressed.canonicalMessageID
            hitIsUser = pressed.isUser
        } else if let region = bubbleRegions.first(where: { $0.viewportRect.insetBy(dx: -4, dy: -4).contains(vpPoint) }) {
            copyText = region.copyText
            codeText = region.codeBlocks.first(where: { $0.viewportRect.contains(vpPoint) })?.text
            hitMessageID = region.messageID
            hitCanonicalID = region.canonicalMessageID
            hitIsUser = region.isUser
        }

        pendingMacFeedbackMessageID = nil
        pendingMacReplyTarget = nil
        pendingMacStarTarget = nil
        let activeSnapshot = pending?.snapshot ?? sent?.snapshot
        let canFeedback = Self.canFeedback(messageID: hitMessageID, isUser: hitIsUser, in: activeSnapshot)
        let canStarMessage: Bool = {
            guard spaceStore != nil, let text = copyText, !text.isEmpty, !hitCanonicalID.isEmpty,
                  !hitCanonicalID.hasPrefix("outgoing-"), !hitCanonicalID.hasPrefix("local-"), !hitCanonicalID.hasSuffix(":streaming") else {
                return false
            }
            let itemID = SpaceItem.messageItemID(for: hitCanonicalID)
            pendingMacStarTarget = (itemID: itemID, messageID: hitCanonicalID, content: text, source: hitIsUser ? .user : .momo)
            return true
        }()
        let makeStarMenuItem: () -> NSMenuItem? = { [weak self] in
            guard let self, canStarMessage, let target = self.pendingMacStarTarget, let store = self.spaceStore else { return nil }
            let starred = store.isStarred(target.itemID)
            let title = String(localized: starred ? "取消收藏" : "收藏", bundle: AppLanguage.resourceBundle)
            let item = NSMenuItem(title: title, action: #selector(toggleMacMessageStar(_:)), keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: starred ? "bookmark.fill" : "bookmark", accessibilityDescription: nil)
            return item
        }
        let canReply: Bool = {
            guard onReplyToMessage != nil, let text = copyText, !text.isEmpty, !hitCanonicalID.isEmpty,
                  let snap = activeSnapshot,
                  let msg = snap.messages.first(where: {
                      ChatReplyReference.matchesMessageID($0.resolvedCanonicalMessageID, target: hitCanonicalID)
                          || ChatReplyReference.matchesMessageID($0.id, target: hitMessageID)
                  }),
                  msg.canReply else { return false }
            let ref = ChatReplyReference(messageID: msg.resolvedCanonicalMessageID, role: ChatReplyReference.Role(rawRole: msg.role), excerpt: text)
            guard ref.isValid else { return false }
            pendingMacReplyTarget = ref
            return true
        }()
        let makeReplyMenuItem: () -> NSMenuItem? = { [weak self] in
            guard let self, canReply, self.pendingMacReplyTarget != nil else { return nil }
            let item = NSMenuItem(title: String(localized: "回复", bundle: AppLanguage.resourceBundle),
                                  action: #selector(replyToMacMessage(_:)), keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: "arrowshape.turn.up.left", accessibilityDescription: nil)
            return item
        }
        let makeFeedbackMenuItem: () -> NSMenuItem? = { [weak self] in
            guard let self, canFeedback else { return nil }
            let currentReaction = ChatMessageReaction.normalize(activeSnapshot?.messageFeedback[hitMessageID])
            self.pendingMacFeedbackMessageID = hitMessageID
            let parentItem = NSMenuItem(title: String(localized: "表态", bundle: AppLanguage.resourceBundle), action: nil, keyEquivalent: "")
            parentItem.image = NSImage(systemSymbolName: "face.smiling", accessibilityDescription: nil)
            let submenu = NSMenu(title: String(localized: "表态", bundle: AppLanguage.resourceBundle))
            for opt in Self.reactionMenuOptions() {
                let isSelected = currentReaction == opt.reaction.rawValue
                let item = NSMenuItem(title: opt.title, action: #selector(selectMacMessageFeedback(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = isSelected ? "" : opt.reaction.rawValue
                item.state = isSelected ? .on : .off
                item.image = NSImage(systemSymbolName: opt.symbol, accessibilityDescription: nil)
                submenu.addItem(item)
            }
            parentItem.submenu = submenu
            return parentItem
        }

        if hasNativeSelectionCopy {
            if let copyText {
                pendingMacCopyText = copyText
                menu.addItem(.separator())
                if let replyItem = makeReplyMenuItem() { menu.addItem(replyItem) }
                if let starItem = makeStarMenuItem() { menu.addItem(starItem) }
                if let feedbackItem = makeFeedbackMenuItem() { menu.addItem(feedbackItem) }
                let fullItem = NSMenuItem(title: String(localized: "拷贝整条消息", bundle: AppLanguage.resourceBundle),
                                          action: #selector(copyMacFullMessage(_:)), keyEquivalent: "")
                fullItem.target = self
                fullItem.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
                menu.addItem(fullItem)
            }
            return
        }

        menu.removeAllItems()
        guard let copyText else { return }
        if let feedbackItem = makeFeedbackMenuItem() {
            menu.addItem(feedbackItem)
            menu.addItem(.separator())
        }
        if let replyItem = makeReplyMenuItem() {
            menu.addItem(replyItem)
        }
        if let starItem = makeStarMenuItem() {
            menu.addItem(starItem)
        }
        pendingMacCopyText = copyText
        let copyItem = NSMenuItem(title: String(localized: "拷贝", bundle: AppLanguage.resourceBundle),
                                  action: #selector(copyMacFullMessage(_:)), keyEquivalent: "")
        copyItem.target = self
        copyItem.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        menu.addItem(copyItem)

        if let codeText {
            pendingMacCodeText = codeText
            let codeItem = NSMenuItem(title: String(localized: "拷贝代码", bundle: AppLanguage.resourceBundle),
                                      action: #selector(copyMacCodeBlock(_:)), keyEquivalent: "")
            codeItem.target = self
            codeItem.image = NSImage(systemSymbolName: "chevron.left.forwardslash.chevron.right", accessibilityDescription: nil)
            menu.addItem(codeItem)
        }
    }

    @objc private func replyToMacMessage(_ sender: Any?) {
        if let ref = pendingMacReplyTarget {
            onReplyToMessage?(ref, true)
        }
    }

    @objc private func toggleMacMessageStar(_ sender: Any?) {
        guard let target = pendingMacStarTarget, let store = spaceStore else { return }
        Task {
            await store.toggleStar(
                itemID: target.itemID,
                messageID: target.messageID,
                content: target.content,
                source: target.source
            )
        }
    }

    @objc private func selectMacMessageFeedback(_ sender: NSMenuItem) {
        guard let messageID = pendingMacFeedbackMessageID else { return }
        let raw = (sender.representedObject as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextReaction = (raw?.isEmpty == false) ? ChatMessageReaction.normalize(raw) : nil
        onMessageFeedback(messageID, nextReaction)
    }

    @objc private func copyMacFullMessage(_ sender: Any?) {
        if let text = pendingMacCopyText { Self.copyTextToPasteboard(text) }
    }

    @objc private func copyMacCodeBlock(_ sender: Any?) {
        if let code = pendingMacCodeText { Self.copyTextToPasteboard(code) }
    }
}
#endif

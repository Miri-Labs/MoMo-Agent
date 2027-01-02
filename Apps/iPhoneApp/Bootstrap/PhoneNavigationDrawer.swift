import SwiftUI
import UIKit
import MoMoAgentClient
import MoMoArchive

// MARK: - Pure Drawer Gesture Math (Unit-Testable)

enum PhoneDrawerGestureMath {
    static let maxDrawerWidth: CGFloat = 306
    static let widthFraction: CGFloat = 0.80
    static let minDrawerWidth: CGFloat = 260
    static let openThresholdProgress: CGFloat = 0.34
    static let closeThresholdProgress: CGFloat = 0.66
    static let snapVelocityThreshold: CGFloat = 420
    static let horizontalDominanceRatio: CGFloat = 1.15

    static func drawerWidth(for containerWidth: CGFloat) -> CGFloat {
        guard containerWidth > 0 else { return maxDrawerWidth }
        let proportional = floor(containerWidth * widthFraction)
        return min(maxDrawerWidth, max(minDrawerWidth, proportional))
    }

    static func progress(isOpen: Bool, dragTranslation: CGFloat?, drawerWidth: CGFloat) -> CGFloat {
        let base: CGFloat = isOpen ? 1 : 0
        guard let dragTranslation, drawerWidth > 1 else { return base }
        return min(1, max(0, base + dragTranslation / drawerWidth))
    }

    static func shouldSettleOpen(progress: CGFloat, velocityX: CGFloat, wasOpen: Bool) -> Bool {
        if velocityX >= snapVelocityThreshold { return true }
        if velocityX <= -snapVelocityThreshold { return false }
        let threshold = wasOpen ? closeThresholdProgress : openThresholdProgress
        return progress >= threshold
    }

    static func isHorizontalIntent(velocity: CGPoint, direction: CGFloat) -> Bool {
        guard velocity.x * direction > 0 else { return false }
        return abs(velocity.x) >= abs(velocity.y) * horizontalDominanceRatio
    }
}

// MARK: - Slide-Out Drawer Container

struct PhoneNavigationDrawerContainer<Drawer: View, Content: View>: View {
    @Binding var isOpen: Bool
    let isEdgeGestureEnabled: Bool
    @ViewBuilder let drawer: (_ width: CGFloat) -> Drawer
    @ViewBuilder let content: () -> Content

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var containerWidth: CGFloat = 393
    @State private var dragTranslation: CGFloat?
    @State private var isDrawerMounted = false
    @State private var unmountTask: Task<Void, Never>?

    private var drawerWidth: CGFloat {
        PhoneDrawerGestureMath.drawerWidth(for: containerWidth)
    }

    private var progress: CGFloat {
        PhoneDrawerGestureMath.progress(
            isOpen: isOpen,
            dragTranslation: dragTranslation,
            drawerWidth: drawerWidth
        )
    }

    private var settleAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.90)
    }

    var body: some View {
        let currentProgress = progress
        let isDisplaced = currentProgress > 0.001
        let shouldMountDrawer = isDrawerMounted || isOpen || isDisplaced

        ZStack(alignment: .leading) {
            if shouldMountDrawer {
                MoMoPalette.sidebar
                    .ignoresSafeArea()

                drawer(drawerWidth)
                    .frame(width: drawerWidth)
                    .frame(maxHeight: .infinity)
                    .opacity(0.45 + 0.55 * currentProgress)
                    .offset(x: -18 * (1 - currentProgress))
                    .allowsHitTesting(isOpen && dragTranslation == nil)
                    .accessibilityHidden(!isOpen)
            }

            content()
                .overlay {
                    if isDisplaced {
                        Color.black
                            .opacity((colorScheme == .dark ? 0.28 : 0.06) * currentProgress)
                            .ignoresSafeArea()
                            .contentShape(Rectangle())
                            .onTapGesture {
                                setDrawerOpen(false)
                            }
                            .accessibilityLabel(String(localized: "关闭菜单"))
                            .accessibilityAddTraits(.isButton)
                            .accessibilityIdentifier("drawer.scrim")
                    }
                }
                .overlay(alignment: .leading) {
                    if isDisplaced {
                        Rectangle()
                            .fill(MoMoPalette.line.opacity(currentProgress))
                            .frame(width: 0.5)
                            .ignoresSafeArea()
                            .allowsHitTesting(false)
                    }
                }
                .background {
                    if isDisplaced {
                        MoMoPalette.canvas
                            .ignoresSafeArea()
                            .shadow(
                                color: Color.black.opacity((colorScheme == .dark ? 0.52 : 0.11) * currentProgress),
                                radius: 20,
                                x: -8,
                                y: 0
                            )
                    }
                }
                .offset(x: drawerWidth * currentProgress)
        }
        .background {
            PhoneDrawerEdgeGestureBridge(
                isOpen: isOpen,
                isEdgeGestureEnabled: isEdgeGestureEnabled,
                onDragChanged: { translationX in
                    handleDragChanged(translationX)
                },
                onDragEnded: { translationX, velocityX in
                    handleDragEnded(translationX: translationX, velocityX: velocityX)
                },
                onDragCancelled: {
                    setDrawerOpen(isOpen)
                }
            )
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if width > 0, abs(containerWidth - width) > 0.5 {
                containerWidth = width
            }
        }
        .onChange(of: isOpen, initial: true) { _, open in
            if open {
                unmountTask?.cancel()
                unmountTask = nil
                isDrawerMounted = true
                dismissKeyboard()
            } else {
                if dragTranslation != nil {
                    dragTranslation = nil
                }
                if isDrawerMounted {
                    dismissKeyboard()
                }
                scheduleUnmountIfSettled()
            }
        }
    }

    private func handleDragChanged(_ translationX: CGFloat) {
        if !isDrawerMounted {
            unmountTask?.cancel()
            unmountTask = nil
            isDrawerMounted = true
        }
        if dragTranslation == nil {
            dismissKeyboard()
        }
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            dragTranslation = translationX
        }
    }

    private func handleDragEnded(translationX: CGFloat, velocityX: CGFloat) {
        let currentProgress = PhoneDrawerGestureMath.progress(
            isOpen: isOpen,
            dragTranslation: translationX,
            drawerWidth: drawerWidth
        )
        let nextOpen = PhoneDrawerGestureMath.shouldSettleOpen(
            progress: currentProgress,
            velocityX: velocityX,
            wasOpen: isOpen
        )
        setDrawerOpen(nextOpen)
    }

    private func setDrawerOpen(_ open: Bool) {
        dismissKeyboard()
        if open {
            unmountTask?.cancel()
            unmountTask = nil
            isDrawerMounted = true
        }
        withAnimation(settleAnimation) {
            dragTranslation = nil
            isOpen = open
        }
        if !open {
            scheduleUnmountIfSettled()
        }
    }

    private func scheduleUnmountIfSettled() {
        unmountTask?.cancel()
        guard isDrawerMounted, !isOpen, dragTranslation == nil else { return }
        if reduceMotion {
            isDrawerMounted = false
            return
        }
        unmountTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(420))
            guard !Task.isCancelled, !isOpen, dragTranslation == nil else { return }
            isDrawerMounted = false
        }
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

// MARK: - Native UIKit Screen-Edge & Close Pan Bridge (Zero Secondary-Page / Pager Conflict)

private struct PhoneDrawerEdgeGestureBridge: UIViewRepresentable {
    let isOpen: Bool
    let isEdgeGestureEnabled: Bool
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: (CGFloat, CGFloat) -> Void
    let onDragCancelled: () -> Void

    func makeUIView(context: Context) -> PhoneDrawerGestureHostView {
        PhoneDrawerGestureHostView()
    }

    func updateUIView(_ view: PhoneDrawerGestureHostView, context: Context) {
        view.isDrawerOpen = isOpen
        view.isEdgeGestureEnabled = isEdgeGestureEnabled
        view.onDragChanged = onDragChanged
        view.onDragEnded = onDragEnded
        view.onDragCancelled = onDragCancelled
        view.attachRecognizersIfNeeded()
    }

    static func dismantleUIView(_ view: PhoneDrawerGestureHostView, coordinator: ()) {
        view.detachRecognizers()
    }
}

@MainActor
private final class PhoneDrawerGestureHostView: UIView, UIGestureRecognizerDelegate {
    var isDrawerOpen = false
    var isEdgeGestureEnabled = true
    var onDragChanged: ((CGFloat) -> Void)?
    var onDragEnded: ((CGFloat, CGFloat) -> Void)?
    var onDragCancelled: (() -> Void)?

    private weak var attachedHostView: UIView?
    private var isTrackingPan = false
    private lazy var openEdgePan: UIScreenEdgePanGestureRecognizer = {
        let g = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        g.edges = .left
        g.delegate = self
        return g
    }()

    private lazy var closePan: UIPanGestureRecognizer = {
        let g = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        g.maximumNumberOfTouches = 1
        g.delegate = self
        return g
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        backgroundColor = .clear
        isUserInteractionEnabled = false
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        attachRecognizersIfNeeded()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            detachRecognizers()
        } else {
            attachRecognizersIfNeeded()
        }
    }

    func attachRecognizersIfNeeded() {
        guard window != nil, let target = resolveGestureTargetView() else { return }
        if attachedHostView === target { return }
        detachRecognizers()
        target.addGestureRecognizer(openEdgePan)
        target.addGestureRecognizer(closePan)
        attachedHostView = target
    }

    private func resolveGestureTargetView() -> UIView? {
        var candidate = superview
        while let current = candidate {
            if current.next is UIViewController {
                return current
            }
            candidate = current.superview
        }
        return superview
    }

    func detachRecognizers() {
        if let host = attachedHostView {
            host.removeGestureRecognizer(openEdgePan)
            host.removeGestureRecognizer(closePan)
        }
        attachedHostView = nil
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard let host = attachedHostView else { return }
        let translationX = recognizer.translation(in: host).x
        let velocityX = recognizer.velocity(in: host).x
        switch recognizer.state {
        case .began:
            isTrackingPan = true
            onDragChanged?(translationX)
        case .changed:
            guard isTrackingPan else { return }
            onDragChanged?(translationX)
        case .ended:
            guard isTrackingPan else { return }
            isTrackingPan = false
            onDragEnded?(translationX, velocityX)
        case .cancelled, .failed:
            guard isTrackingPan else { return }
            isTrackingPan = false
            onDragCancelled?()
        default:
            break
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === closePan {
            guard isDrawerOpen else { return false }
            // Never steal horizontal cursor/selection drags inside the drawer search TextField.
            return !Self.isDescendantOfTextInput(touch.view)
        }
        return true
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let host = attachedHostView, let window else { return false }
        if gestureRecognizer === openEdgePan {
            guard canBeginEdgeOpen(in: window) else { return false }
            let velocity = openEdgePan.velocity(in: host)
            return PhoneDrawerGestureMath.isHorizontalIntent(velocity: velocity, direction: 1)
        }
        if gestureRecognizer === closePan {
            guard isDrawerOpen, !Self.hasPresentedModal(in: window) else { return false }
            let velocity = closePan.velocity(in: host)
            return PhoneDrawerGestureMath.isHorizontalIntent(velocity: velocity, direction: -1)
        }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // Only compete with UIScrollView pan recognizers (e.g. horizontal day pagers) when an
        // edge open is actually eligible. Never delay taps/long-presses or native pop gestures.
        guard gestureRecognizer === openEdgePan,
              let window,
              canBeginEdgeOpen(in: window),
              otherGestureRecognizer is UIPanGestureRecognizer,
              !(otherGestureRecognizer is UIScreenEdgePanGestureRecognizer) else {
            return false
        }
        return otherGestureRecognizer.view is UIScrollView
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }

    private func canBeginEdgeOpen(in window: UIWindow) -> Bool {
        isEdgeGestureEnabled
            && !isDrawerOpen
            && !Self.hasPresentedModal(in: window)
            && !Self.hasActiveTextInputFirstResponder(in: window)
            && !Self.hasPushedNavigationController(in: window)
    }

    private static func isDescendantOfTextInput(_ view: UIView?) -> Bool {
        var current = view
        while let candidate = current {
            if candidate is UITextField || candidate is UITextView {
                return true
            }
            current = candidate.superview
        }
        return false
    }

    private static func hasPresentedModal(in window: UIWindow) -> Bool {
        func check(_ controller: UIViewController?) -> Bool {
            guard let controller else { return false }
            if controller.presentedViewController != nil { return true }
            return controller.children.contains(where: check)
        }
        return check(window.rootViewController)
    }

    private static func hasPushedNavigationController(in window: UIWindow) -> Bool {
        func check(_ controller: UIViewController?) -> Bool {
            guard let controller else { return false }
            if let tab = controller as? UITabBarController {
                return check(tab.selectedViewController)
            }
            if let nav = controller as? UINavigationController, nav.viewControllers.count > 1 {
                return true
            }
            return controller.children.contains(where: check)
        }
        return check(window.rootViewController)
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
}

// MARK: - Left Navigation Drawer Panel (Phase 1: 选项卡 / 更多 / 设置与真实搜索)

struct PhoneNavigationDrawerPanel: View {
    let runtime: PhoneRuntime
    @Binding var selectedTab: PhoneTab
    let onSelectTab: (PhoneTab) -> Void
    let onOpenSpace: (SpaceContentSegment?, String) -> Void
    let onOpenConnectors: () -> Void
    let onOpenSettings: () -> Void
    let onJumpToChatMessage: (String) -> Void
    let onOpenMemory: (String) -> Void
    let onOpenLocalTranscript: (SourceReference) -> Void
    let onOpenRemoteTranscript: (RecordingSearchMatch) -> Void

    @State private var searchQuery = ""
    @State private var inMemoryHits: [DrawerSearchEntry] = []
    @State private var localTranscriptHits: [DrawerTranscriptHit] = []
    @State private var remoteTranscriptHits: [RecordingSearchMatch] = []
    @State private var isSearchingTranscripts = false
    @FocusState private var searchFocused: Bool

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isMacReady: Bool {
        runtime.remoteAgent.connectionManager.state == .ready
    }

    private var spaceItemCount: Int {
        runtime.remoteAgent.space.totalCount ?? runtime.remoteAgent.space.items.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            drawerHeader
            ScrollView {
                if trimmedQuery.isEmpty {
                    defaultNavigationContent
                } else {
                    searchResultsContent
                }
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
            drawerFooter
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(MoMoPalette.sidebar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("drawer.panel")
        .onChange(of: trimmedQuery) { _, query in
            inMemoryHits = computeInMemoryHits(for: query)
        }
        .task(id: trimmedQuery) {
            await runTranscriptSearch(for: trimmedQuery)
        }
        .onDisappear {
            searchFocused = false
            searchQuery = ""
            inMemoryHits = []
            localTranscriptHits = []
            remoteTranscriptHits = []
            isSearchingTranscripts = false
        }
    }

    private var drawerHeader: some View {
        HStack(spacing: 10) {
            PhoneBrandWordmark(.momo, size: 20)
            Spacer()
            if runtime.remoteAgent.connection != nil {
                Circle()
                    .fill(isMacReady ? MoMoPalette.liveDot : MoMoPalette.tertiaryInk)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 18)
    }

    private var defaultNavigationContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionLabel("选项卡")
            VStack(spacing: 2) {
                drawerTabRow(tab: .chat, title: "聊天", icon: "bubble.left.and.bubble.right", id: "drawer.tab.chat")
                drawerTabRow(tab: .today, title: "今日", icon: "sun.horizon", id: "drawer.tab.today")
                drawerTabRow(tab: .transcripts, title: "转录", icon: "doc.text", id: "drawer.tab.transcripts")
            }

            Rectangle()
                .fill(MoMoPalette.line)
                .frame(height: 0.5)
                .padding(.horizontal, 10)
                .padding(.vertical, 14)

            sectionLabel("更多")
            VStack(spacing: 2) {
                drawerActionRow(
                    title: "资源库",
                    icon: "rectangle.stack",
                    meta: spaceItemCount > 0 ? "\(spaceItemCount)" : nil,
                    id: "drawer.more.space"
                ) {
                    onOpenSpace(nil, "")
                }
                drawerActionRow(
                    title: "连接器",
                    icon: "link",
                    meta: nil,
                    id: "drawer.more.connectors"
                ) {
                    onOpenConnectors()
                }
            }
        }
        .padding(.bottom, 12)
    }

    private func sectionLabel(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(MoMoPalette.muted)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
    }

    private func drawerTabRow(tab: PhoneTab, title: LocalizedStringKey, icon: String, id: String) -> some View {
        let active = selectedTab == tab
        return Button {
            onSelectTab(tab)
        } label: {
            HStack(spacing: 13) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: active ? .medium : .regular))
                    .foregroundStyle(MoMoPalette.ink)
                    .frame(width: 22, height: 22)
                Text(title)
                    .font(.system(size: 16, weight: active ? .semibold : .regular))
                    .foregroundStyle(MoMoPalette.ink)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(active ? MoMoPalette.activeFill : Color.clear, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? [.isSelected] : [])
        .accessibilityIdentifier(id)
    }

    private func drawerActionRow(
        title: LocalizedStringKey,
        icon: String,
        meta: String?,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 13) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(MoMoPalette.ink)
                    .frame(width: 22, height: 22)
                Text(title)
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(MoMoPalette.ink)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let meta {
                    Text(meta)
                        .font(.system(size: 12.5).monospacedDigit())
                        .foregroundStyle(MoMoPalette.muted)
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private var drawerFooter: some View {
        HStack(spacing: 9) {
            Button {
                searchFocused = false
                onOpenSettings()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(MoMoPalette.ink)
                    .frame(width: 42, height: 42)
                    .background(MoMoPalette.paper, in: Circle())
                    .overlay {
                        Circle().strokeBorder(MoMoPalette.borderStrong, lineWidth: 0.5)
                    }
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .overlay(alignment: .topTrailing) {
                PhoneSettingsUpdateDot(updater: runtime.updater)
            }
            .accessibilityLabel("设置")
            .accessibilityIdentifier("remote.settings")

            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(MoMoPalette.muted)
                TextField("搜索", text: $searchQuery)
                    .font(.system(size: 15))
                    .foregroundStyle(MoMoPalette.ink)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .focused($searchFocused)
                    .accessibilityIdentifier("drawer.search.input")
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(MoMoPalette.muted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清空搜索")
                    .accessibilityIdentifier("drawer.search.clear")
                }
            }
            .padding(.horizontal, 13)
            .frame(height: 42)
            .background(MoMoPalette.paper, in: Capsule())
            .overlay {
                Capsule().strokeBorder(MoMoPalette.borderStrong, lineWidth: 0.5)
            }
        }
        .padding(.top, 10)
    }

    // MARK: - Real Cross-Domain Search (Space + Chat + Memory + Transcripts)

    private func computeInMemoryHits(for q: String) -> [DrawerSearchEntry] {
        guard !q.isEmpty else { return [] }
        var hits: [DrawerSearchEntry] = []

        // 1. Resource Library (Space)
        var spaceCount = 0
        for item in runtime.remoteAgent.space.items {
            if spaceCount >= 5 { break }
            let matched = item.title.localizedCaseInsensitiveContains(q)
                || item.excerpt.localizedCaseInsensitiveContains(q)
                || item.badge.localizedCaseInsensitiveContains(q)
                || (item.content?.localizedCaseInsensitiveContains(q) ?? false)
            guard matched else { continue }
            let isMedia = item.itemType == .image || item.itemType == .video
            let subtitle = item.excerpt.isEmpty ? item.badge : item.excerpt
            hits.append(DrawerSearchEntry(
                id: "space:\(item.id)",
                title: item.title.isEmpty ? item.badge : item.title,
                tag: isMedia ? String(localized: "影音") : String(localized: "资源库"),
                subtitle: subtitle,
                action: {
                    searchFocused = false
                    onOpenSpace(isMedia ? .media : .files, item.title.isEmpty ? q : item.title)
                }
            ))
            spaceCount += 1
        }

        // 2. Loaded Chat Messages (newest first)
        if let messages = runtime.remoteAgent.store?.messages {
            var chatCount = 0
            for msg in messages.reversed() {
                if chatCount >= 5 { break }
                let text = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
                let attMatch = msg.attachments?.first { $0.displayTitleWithoutExtension.localizedCaseInsensitiveContains(q) }
                let textMatched = !text.isEmpty && text.localizedCaseInsensitiveContains(q)
                guard textMatched || attMatch != nil else { continue }
                let preview = textMatched ? Self.singleLineSnippet(text, matching: q) : (attMatch?.displayTitleWithoutExtension ?? "")
                hits.append(DrawerSearchEntry(
                    id: "chat:\(msg.id)",
                    title: preview,
                    tag: String(localized: "聊天"),
                    subtitle: msg.role == "user" ? String(localized: "我") : "MoMo",
                    action: {
                        searchFocused = false
                        onJumpToChatMessage(msg.id)
                    }
                ))
                chatCount += 1
            }
        }

        // 3. Long-Term Memory Notebooks
        if let memories = runtime.remoteAgent.context?.memories {
            var memCount = 0
            for mem in memories {
                if memCount >= 4 { break }
                guard mem.text.localizedCaseInsensitiveContains(q)
                    || (mem.path?.localizedCaseInsensitiveContains(q) ?? false) else { continue }
                let firstLine = Self.firstNonEmptyLine(mem.text)
                let displayTitle = firstLine.isEmpty ? (mem.path ?? mem.kind) : firstLine
                hits.append(DrawerSearchEntry(
                    id: "memory:\(mem.id)",
                    title: displayTitle,
                    tag: String(localized: "记忆"),
                    subtitle: Self.singleLineSnippet(mem.text, matching: q),
                    action: {
                        searchFocused = false
                        onOpenMemory(mem.id)
                    }
                ))
                memCount += 1
            }
        }

        return hits
    }

    private var combinedSearchHits: [DrawerSearchEntry] {
        let q = trimmedQuery
        guard !q.isEmpty else { return [] }
        var hits = inMemoryHits

        // 4. Transcripts (remote + local deduplicated)
        let remoteSources = Set(remoteTranscriptHits.compactMap { $0.citationURL.flatMap(RecordingSourceURL.source(for:)) })
        for hit in remoteTranscriptHits.prefix(4) {
            hits.append(DrawerSearchEntry(
                id: "remote-tx:\(hit.id)",
                title: Self.singleLineSnippet(hit.text, matching: q),
                tag: String(localized: "转录"),
                subtitle: hit.speaker ?? String(localized: "转录"),
                action: {
                    searchFocused = false
                    onOpenRemoteTranscript(hit)
                }
            ))
        }
        for hit in localTranscriptHits where !remoteSources.contains(hit.source) {
            hits.append(DrawerSearchEntry(
                id: "local-tx:\(hit.id)",
                title: Self.singleLineSnippet(hit.text, matching: q),
                tag: String(localized: "转录"),
                subtitle: hit.subtitle,
                action: {
                    searchFocused = false
                    onOpenLocalTranscript(hit.source)
                }
            ))
        }

        return hits
    }

    @ViewBuilder
    private var searchResultsContent: some View {
        let hits = combinedSearchHits
        VStack(alignment: .leading, spacing: 4) {
            if !hits.isEmpty {
                sectionLabel("搜索结果")
                ForEach(hits) { hit in
                    Button(action: hit.action) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text(hit.title)
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(MoMoPalette.ink)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Text(hit.tag)
                                    .font(.system(size: 11))
                                    .foregroundStyle(MoMoPalette.muted)
                            }
                            if !hit.subtitle.isEmpty {
                                Text(hit.subtitle)
                                    .font(.system(size: 12))
                                    .foregroundStyle(MoMoPalette.muted)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("drawer.search.hit.\(hit.id)")
                }
            } else if isSearchingTranscripts {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在搜索…")
                        .font(.system(size: 13))
                        .foregroundStyle(MoMoPalette.muted)
                }
                .padding(.horizontal, 12)
                .padding(.top, 16)
            } else {
                Text("没有找到相关内容")
                    .font(.system(size: 13.5))
                    .foregroundStyle(MoMoPalette.muted)
                    .padding(.horizontal, 12)
                    .padding(.top, 16)
                    .accessibilityIdentifier("drawer.search.empty")
            }
        }
        .padding(.bottom, 12)
    }

    private func runTranscriptSearch(for term: String) async {
        localTranscriptHits = []
        remoteTranscriptHits = []
        guard !term.isEmpty, term.utf8.count <= 256 else {
            isSearchingTranscripts = false
            return
        }
        isSearchingTranscripts = true
        defer {
            if !Task.isCancelled {
                isSearchingTranscripts = false
            }
        }
        do {
            try await Task.sleep(for: .milliseconds(220))
        } catch {
            return
        }
        guard !Task.isCancelled else { return }

        async let localTask: [DrawerTranscriptHit] = searchLocalTranscripts(term)
        async let remoteTask: [RecordingSearchMatch] = searchRemoteTranscripts(term)
        let (local, remote) = await (localTask, remoteTask)
        guard !Task.isCancelled else { return }
        localTranscriptHits = local
        remoteTranscriptHits = remote
    }

    private func searchLocalTranscripts(_ term: String) async -> [DrawerTranscriptHit] {
        do {
            let page = try await runtime.archive.searchTranscriptsPage(query: term, limit: 6, cursor: nil)
            var out: [DrawerTranscriptHit] = []
            for hit in page.items {
                if Task.isCancelled { return [] }
                guard (try? await runtime.archive.validateSources([hit.source])) != nil,
                      let summary = try? await runtime.archive.recordingSummary(sessionID: hit.source.sessionID) else {
                    continue
                }
                let dateLabel = RecordingDatePresentation.title(summary.recordedAt, offset: 0)
                out.append(DrawerTranscriptHit(
                    id: "\(hit.source.sessionID.uuidString):\(hit.source.spanID.uuidString)",
                    source: hit.source,
                    text: hit.text,
                    subtitle: dateLabel
                ))
            }
            return out
        } catch {
            return []
        }
    }

    private func searchRemoteTranscripts(_ term: String) async -> [RecordingSearchMatch] {
        guard let client = runtime.remoteAgent.backendDataClient else { return [] }
        return (try? await client.searchRecordings(term)) ?? []
    }

    private static func firstNonEmptyLine(_ text: String) -> String {
        for raw in text.split(whereSeparator: \.isNewline) {
            let cleaned = raw.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "#*- ")))
            if !cleaned.isEmpty { return String(cleaned.prefix(60)) }
        }
        return ""
    }

    private static func singleLineSnippet(_ text: String, matching query: String) -> String {
        guard let range = text.range(of: query, options: .caseInsensitive) else {
            return collapseWhitespace(String(text.prefix(120)), maxLength: 80)
        }
        let windowStart = text.index(range.lowerBound, offsetBy: -36, limitedBy: text.startIndex) ?? text.startIndex
        let windowEnd = text.index(range.upperBound, offsetBy: 96, limitedBy: text.endIndex) ?? text.endIndex
        let collapsed = collapseWhitespace(String(text[windowStart..<windowEnd]), maxLength: 84)
        let prefix = windowStart > text.startIndex ? "…" : ""
        let suffix = windowEnd < text.endIndex ? "…" : ""
        return prefix + collapsed + suffix
    }

    private static func collapseWhitespace(_ slice: String, maxLength: Int) -> String {
        let joined = slice.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return joined.count > maxLength ? String(joined.prefix(maxLength)) : joined
    }
}

private struct DrawerTranscriptHit: Identifiable, Sendable {
    let id: String
    let source: SourceReference
    let text: String
    let subtitle: String
}

private struct DrawerSearchEntry: Identifiable {
    let id: String
    let title: String
    let tag: String
    let subtitle: String
    let action: () -> Void
}

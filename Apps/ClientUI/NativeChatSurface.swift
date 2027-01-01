#if os(iOS)
import SwiftUI
import UIKit
import MoMoAgentClient
import MoMoContracts

// MARK: - NativeChatCollectionView

@MainActor
final class NativeChatCollectionView: UICollectionView {
    var onLayoutChange: (() -> Void)?
    private var lastSize: CGSize = .zero
    private var lastContentHeight: CGFloat = 0

    // Read-only transcript: never steal first responder from ComposerUITextView's IME session.
    override var canBecomeFirstResponder: Bool { false }

    override func layoutSubviews() {
        super.layoutSubviews()
        let sizeChanged = bounds.size != lastSize && bounds.width > 0 && bounds.height > 0
        let heightChanged = abs(contentSize.height - lastContentHeight) > 0.5 && bounds.height > 0
        if sizeChanged { lastSize = bounds.size }
        if heightChanged { lastContentHeight = contentSize.height }
        if sizeChanged || heightChanged { onLayoutChange?() }
    }
}

// MARK: - SwiftUI Bridge

struct NativeChatSurface: UIViewRepresentable {
    let snapshot: ChatRenderSnapshot
    let scrollRequest: ChatScrollRequest
    let composerScroll: ComposerScroll?
    let dark: Bool
    let reduceMotion: Bool
    let scale: CGFloat
    let headerInset: CGFloat
    let baseBottomInset: CGFloat
    let active: Bool
    let open: (URL) -> Void
    let regenerate: (String) -> Void
    let readingPosition: (ChatReadingPosition) -> Void
    let systemAction: (UUID) -> Void
    let attachment: (UUID) -> Void
    var attachmentAction: ((UUID, ChatAttachmentAction) -> Void)? = nil
    var cancelAttachmentUpload: (UUID) -> Void = { _ in }
    let retryMessage: (UUID) -> Void
    let quickReply: (String) -> Void
    let messageFeedback: (String, String?) -> Void
    let choiceDecision: (ChatChoiceDecisionRequest) -> Void
    var onReplyToMessage: ((ChatReplyReference, Bool) -> Void)? = nil
    var onOpenWorkDetail: ((String) -> Void)? = nil
    var onRequestComposerFocus: (() -> Void)? = nil
    var spaceStore: SpaceStore? = nil
    var onOpenSpace: (() -> Void)? = nil
    var hiddenMessageIDs: Set<String> = []
    var onReportMessage: ((String) -> Void)? = nil
    let loadOlder: (() -> Void)?
    let dismissKeyboard: (() -> Void)?
    let onJumpStateChange: ((ChatJumpButtonState) -> Void)?

    func makeCoordinator() -> NativeChatCoordinator { NativeChatCoordinator() }

    func makeUIView(context: Context) -> NativeChatCollectionView {
        let layout = UICollectionViewCompositionalLayout { _, _ in
            let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1.0), heightDimension: .estimated(56))
            return NSCollectionLayoutSection(group: .vertical(layoutSize: size, subitems: [.init(layoutSize: size)]))
        }
        let collectionView = NativeChatCollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.alwaysBounceVertical = true
        collectionView.alwaysBounceHorizontal = false
        collectionView.bouncesZoom = false
        collectionView.minimumZoomScale = 1.0
        collectionView.maximumZoomScale = 1.0
        collectionView.pinchGestureRecognizer?.isEnabled = false
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.keyboardDismissMode = .none
        collectionView.selfSizingInvalidation = .enabledIncludingConstraints
        collectionView.accessibilityIdentifier = "assistant.transcript"
        if #available(iOS 26, *) {
            collectionView.contentInsetAdjustmentBehavior = .always
            collectionView.topEdgeEffect.style = .soft
            collectionView.bottomEdgeEffect.style = .soft
        } else {
            collectionView.contentInsetAdjustmentBehavior = .never
        }
        context.coordinator.attach(to: collectionView)
        context.coordinator.sync(with: self, collectionView: collectionView)
        return collectionView
    }

    func updateUIView(_ collectionView: NativeChatCollectionView, context: Context) {
        context.coordinator.sync(with: self, collectionView: collectionView)
    }

    static func dismantleUIView(_ collectionView: NativeChatCollectionView, coordinator: NativeChatCoordinator) {
        coordinator.detach()
    }
}

// MARK: - NativeChatCoordinator (Telegram-inspired Diff, Pin & Zero-Jump Prepend Engine)

@MainActor
final class NativeChatCoordinator: NSObject, UICollectionViewDelegate, UIGestureRecognizerDelegate {
    private struct Appearance: Equatable {
        let dark, reduceMotion, active: Bool
        let scale, headerInset, baseBottomInset: CGFloat
    }
    private struct PrependAnchor { let itemID: String; let offsetFromViewportTop: CGFloat }

    private static let hostedCellID = "NativeHostedCell"
    weak var collectionView: NativeChatCollectionView?
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private var surface: NativeChatSurface?
    let uiState = NativeChatUIState()

    private var lastSnapshot: ChatRenderSnapshot?, lastAppearance: Appearance?, lastScrollRequest: ChatScrollRequest?
    private var lastHiddenMessageIDs: Set<String> = []
    private var lastAppliedDark: Bool?, lastFocusRequestID: String?, lastJumpState: ChatJumpButtonState?
    private var orderedItems: [NativeChatItem] = [], itemsByID: [String: NativeChatItem] = [:]

    private var pinned = true, entryPlaced = false, hasNewMessageBelow = false, pendingJumpToBottom = false
    private var lastContentOffsetY: CGFloat = 0, internalScrollDepth = 0
    private var headerInset: CGFloat = 0, baseBottomInset: CGFloat = 0, keyboardBottomInset: CGFloat = 0
    private var loadOlderInFlight = false, didDismissKeyboardForCurrentDrag = false
    private var loadOlderDebounceTask: Task<Void, Never>?, loadOlderGuardTask: Task<Void, Never>?, readingPositionTask: Task<Void, Never>?
    private var pendingHighlightItemID: String?
    private var highlightFallbackTask: Task<Void, Never>?
    private var pendingQuoteJumpID: String?
    private var pendingQuoteJumpRemainingPages = 0
    private weak var activeSelectionTextView: SelectableChatTextView?

    func attach(to cv: NativeChatCollectionView) {
        collectionView = cv; cv.delegate = self
        cv.register(NativeBubbleCell.self, forCellWithReuseIdentifier: NativeBubbleCell.reuseID)
        cv.register(UICollectionViewCell.self, forCellWithReuseIdentifier: Self.hostedCellID)

        dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: cv) { [weak self] cv, ip, itemID in
            guard let self, let item = self.itemsByID[itemID] else { return UICollectionViewCell() }
            let scale = self.lastAppearance?.scale ?? 1
            switch item {
            case .userTurn(let row):
                let c = cv.dequeueReusableCell(withReuseIdentifier: NativeBubbleCell.reuseID, for: ip) as! NativeBubbleCell
                c.configureUser(row, scale: scale, coordinator: self); return c
            case .assistantBubble(let row):
                let c = cv.dequeueReusableCell(withReuseIdentifier: NativeBubbleCell.reuseID, for: ip) as! NativeBubbleCell
                c.configureAssistant(row, scale: scale, coordinator: self); return c
            default:
                let c = cv.dequeueReusableCell(withReuseIdentifier: Self.hostedCellID, for: ip)
                c.contentConfiguration = NativeHostedRows.configuration(
                    for: item, scale: scale,
                    reduceMotion: self.lastAppearance?.reduceMotion ?? false,
                    active: self.lastAppearance?.active ?? true,
                    coordinator: self
                )
                return c
            }
        }

        let pan = UIPanGestureRecognizer(target: self, action: #selector(dismissKeyboardOnDrag(_:)))
        pan.delegate = self; pan.cancelsTouchesInView = false; cv.addGestureRecognizer(pan)
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleBackgroundTap(_:)))
        tap.delegate = self; tap.cancelsTouchesInView = false; cv.addGestureRecognizer(tap)

        cv.onLayoutChange = { [weak self] in
            guard let self, self.internalScrollDepth == 0 else { return }
            let wasPlaced = self.entryPlaced
            self.applyEntryPlacementIfNeeded()
            if self.pinned && self.entryPlaced && !self.isUserInteracting && !self.pendingJumpToBottom { self.scrollToBottom(animated: false) }
            self.updateJumpButtonState()
            if self.lastAppearance?.active == true && self.entryPlaced && (!wasPlaced || self.pinned) {
                self.scheduleReadingPositionReport()
            }
        }
    }

    func detach() {
        loadOlderDebounceTask?.cancel(); loadOlderGuardTask?.cancel(); readingPositionTask?.cancel(); highlightFallbackTask?.cancel()
        pendingHighlightItemID = nil; pendingQuoteJumpID = nil; pendingQuoteJumpRemainingPages = 0
        activeSelectionTextView?.deactivateInPlaceSelection(); activeSelectionTextView = nil
        surface?.onJumpStateChange?(.hidden)
        collectionView?.onLayoutChange = nil; collectionView?.delegate = nil; collectionView = nil
    }

    func sync(with surface: NativeChatSurface, collectionView cv: NativeChatCollectionView) {
        self.surface = surface
        surface.composerScroll?.setScrollView(cv)
        if let cs = surface.composerScroll {
            setKeyboardBottomInset(cs.bottomInset)
            cs.onBottomInsetChange = { [weak self] in self?.setKeyboardBottomInset($0) }
            cs.onAnimatedJumpToBottom = { [weak self] in self?.jumpToBottomAnimated() }
        }
        let appearance = Appearance(dark: surface.dark, reduceMotion: surface.reduceMotion, active: surface.active,
                                    scale: surface.scale, headerInset: surface.headerInset, baseBottomInset: surface.baseBottomInset)
        let scaleChanged = lastAppearance?.scale != appearance.scale
        let becameActive = lastAppearance?.active != true && appearance.active
        let typingAnimChanged = lastAppearance?.active != appearance.active || lastAppearance?.reduceMotion != appearance.reduceMotion
        let appearanceChanged = lastAppearance != appearance
        let requestChanged = lastScrollRequest != surface.scrollRequest
        let sessionChanged = lastSnapshot?.sessionID != surface.snapshot.sessionID
        let snapshotChanged = lastSnapshot.map { !surface.snapshot.isSameSessionRenderEquivalent(to: $0) } ?? true
        let hiddenChanged = lastHiddenMessageIDs != surface.hiddenMessageIDs

        if appearanceChanged { applyAppearance(appearance); lastAppearance = appearance }
        guard snapshotChanged || requestChanged || appearanceChanged || hiddenChanged else { return }

        if sessionChanged {
            activeSelectionTextView?.deactivateInPlaceSelection(); activeSelectionTextView = nil
            entryPlaced = false; pinned = true; hasNewMessageBelow = false; lastFocusRequestID = nil; loadOlderInFlight = false
            pendingHighlightItemID = nil; highlightFallbackTask?.cancel(); highlightFallbackTask = nil
            pendingQuoteJumpID = nil; pendingQuoteJumpRemainingPages = 0
            uiState.reset()
        }
        if !surface.snapshot.loadingOlderMessages { loadOlderInFlight = false; loadOlderGuardTask?.cancel(); loadOlderGuardTask = nil }

        let prevItems = orderedItems, prevByID = itemsByID
        let newItems = NativeChatModel.buildItems(from: surface.snapshot, hiddenMessageIDs: surface.hiddenMessageIDs)
        let prepend = detectPrependAnchor(oldItems: prevItems, newItems: newItems)
        let appendedNewAssistant = !sessionChanged && entryPlaced && prepend == nil && hasNewAssistantContent(old: prevItems, new: newItems)

        lastSnapshot = surface.snapshot; lastScrollRequest = surface.scrollRequest; lastHiddenMessageIDs = surface.hiddenMessageIDs
        orderedItems = newItems; itemsByID = Dictionary(uniqueKeysWithValues: newItems.map { ($0.id, $0) })
        applyDiff(old: prevItems, oldByID: prevByID, new: newItems, forceAll: scaleChanged && !prevItems.isEmpty, forceTyping: typingAnimChanged, prepend: prepend)

        if let focus = surface.snapshot.focus, focus.requestID != lastFocusRequestID {
            if scrollToMessage(id: focus.messageID, animated: entryPlaced && !appearance.reduceMotion) {
                lastFocusRequestID = focus.requestID; entryPlaced = true; pinned = false
            }
        } else if requestChanged && surface.scrollRequest.destination == .latest && surface.snapshot.focus == nil {
            pinned = true; hasNewMessageBelow = false; entryPlaced = true; scrollToBottom(animated: false)
        } else if !entryPlaced {
            if requestChanged && surface.scrollRequest.destination == .entry { entryPlaced = false }
            applyEntryPlacementIfNeeded()
        } else if prepend == nil {
            if pinned && !isUserInteracting { scrollToBottom(animated: false) }
            else if appendedNewAssistant && !pinned { hasNewMessageBelow = true }
        }
        if let jumpID = pendingQuoteJumpID {
            if findQuotedItemIndex(for: jumpID) != nil {
                pendingQuoteJumpID = nil
                pendingQuoteJumpRemainingPages = 0
                scrollToQuotedMessage(id: jumpID, autoLoadOlder: false)
            } else if prepend != nil,
                      pendingQuoteJumpRemainingPages > 1,
                      surface.snapshot.hasOlderMessages,
                      !surface.snapshot.loadingOlderMessages,
                      surface.snapshot.olderMessagesError == nil {
                pendingQuoteJumpRemainingPages -= 1
                loadOlder()
            } else if !surface.snapshot.hasOlderMessages
                        || surface.snapshot.olderMessagesError != nil
                        || (prepend != nil && pendingQuoteJumpRemainingPages <= 1) {
                pendingQuoteJumpID = nil
                pendingQuoteJumpRemainingPages = 0
            }
        }
        updateJumpButtonState()
        if appearance.active && entryPlaced && (snapshotChanged || requestChanged || becameActive) {
            scheduleReadingPositionReport()
        }
    }

    // MARK: - Diff & Zero-Jump Prepend

    private func detectPrependAnchor(oldItems: [NativeChatItem], newItems: [NativeChatItem]) -> PrependAnchor? {
        guard let cv = collectionView, cv.bounds.height > 0,
              let firstOld = oldItems.first(where: { !$0.sourceMessageIDs.isEmpty }),
              let oldIdx = oldItems.firstIndex(where: { $0.id == firstOld.id }),
              let newIdx = newItems.firstIndex(where: { $0.id == firstOld.id }), newIdx > oldIdx else { return nil }
        for ip in cv.indexPathsForVisibleItems.sorted() where ip.item < oldItems.count {
            let item = oldItems[ip.item]
            if item.id != "__history_loader__", let attrs = cv.layoutAttributesForItem(at: ip) {
                return PrependAnchor(itemID: item.id, offsetFromViewportTop: attrs.frame.minY - cv.contentOffset.y)
            }
        }
        return nil
    }

    private func hasNewAssistantContent(old: [NativeChatItem], new: [NativeChatItem]) -> Bool {
        let oldB = old.compactMap { if case .assistantBubble(let r) = $0 { return r }; return nil }
        let newB = new.compactMap { if case .assistantBubble(let r) = $0 { return r }; return nil }
        if newB.count > oldB.count { return true }
        if let o = oldB.last, let n = newB.last, o.id == n.id, n.markdown.count > o.markdown.count { return true }
        return false
    }

    private func applyDiff(old: [NativeChatItem], oldByID: [String: NativeChatItem], new: [NativeChatItem], forceAll: Bool, forceTyping: Bool, prepend: PrependAnchor?) {
        guard let cv = collectionView else { return }
        let oldIDs = old.map(\.id), newIDs = new.map(\.id)
        if oldIDs == newIDs {
            let changed = forceAll ? newIDs : new.compactMap { (oldByID[$0.id] != $0 || (forceTyping && $0.id == "__typing__")) ? $0.id : nil }
            guard !changed.isEmpty else { return }
            var snap = dataSource.snapshot(); snap.reconfigureItems(changed)
            UIView.performWithoutAnimation { dataSource.apply(snap, animatingDifferences: false) }
            return
        }
        var snap = NSDiffableDataSourceSnapshot<Int, String>(); snap.appendSections([0]); snap.appendItems(newIDs, toSection: 0)
        let oldSet = Set(oldIDs)
        let changed = new.compactMap { oldSet.contains($0.id) && (forceAll || oldByID[$0.id] != $0 || (forceTyping && $0.id == "__typing__")) ? $0.id : nil }
        if !changed.isEmpty { snap.reconfigureItems(changed) }
        UIView.performWithoutAnimation {
            dataSource.apply(snap, animatingDifferences: false)
            if let anchor = prepend, let newIdx = newIDs.firstIndex(of: anchor.itemID) {
                let ip = IndexPath(item: newIdx, section: 0)
                for _ in 0..<3 {
                    cv.layoutIfNeeded()
                    guard let attrs = cv.layoutAttributesForItem(at: ip) else { break }
                    let targetY = max(minY(cv), attrs.frame.minY - anchor.offsetFromViewportTop)
                    let delta = abs(cv.contentOffset.y - targetY)
                    setOffsetInternally(CGPoint(x: 0, y: targetY), in: cv)
                    if delta < 0.5 { break }
                }
            }
        }
    }

    // MARK: - Appearance, Insets & Scroll Math

    private func applyAppearance(_ a: Appearance) {
        guard let cv = collectionView else { return }
        if lastAppliedDark != a.dark {
            lastAppliedDark = a.dark
            cv.overrideUserInterfaceStyle = a.dark ? .dark : .light
            cv.backgroundColor = NativeChatColors.canvas
            cv.tintColor = .systemBlue
        }
        let changed = abs(headerInset - a.headerInset) > 0.5 || abs(baseBottomInset - a.baseBottomInset) > 0.5
        headerInset = a.headerInset; baseBottomInset = a.baseBottomInset
        if changed { applyInsets(preserveBottomPin: pinned) }
        if !a.active { activeSelectionTextView?.deactivateInPlaceSelection(); activeSelectionTextView = nil; reportReadingPositionNow() }
    }

    func setKeyboardBottomInset(_ inset: CGFloat) {
        let clamped = max(0, inset.rounded())
        guard abs(keyboardBottomInset - clamped) > 0.5 else { return }
        keyboardBottomInset = clamped; applyInsets(preserveBottomPin: pinned)
    }

    private func applyInsets(preserveBottomPin: Bool) {
        guard let cv = collectionView else { return }
        let next = UIEdgeInsets(top: max(0, headerInset.rounded()) + 12, left: 0, bottom: max(0, (baseBottomInset + keyboardBottomInset).rounded()) + 16, right: 0)
        guard cv.contentInset != next else { return }
        cv.contentInset = next; cv.verticalScrollIndicatorInsets = next
        if preserveBottomPin && entryPlaced && !isUserInteracting { scrollToBottom(animated: false) }
    }

    private var isUserInteracting: Bool { collectionView.map { $0.isTracking || $0.isDragging || $0.isDecelerating } ?? false }
    private func minY(_ cv: UIScrollView) -> CGFloat { -cv.adjustedContentInset.top }
    private func maxY(_ cv: UIScrollView) -> CGFloat { max(minY(cv), cv.contentSize.height + cv.adjustedContentInset.bottom - cv.bounds.height) }

    private func setOffsetInternally(_ pt: CGPoint, in cv: UIScrollView, animated: Bool = false) {
        internalScrollDepth += 1; defer { internalScrollDepth -= 1 }
        cv.setContentOffset(pt, animated: animated); lastContentOffsetY = pt.y
    }

    func jumpToBottomAnimated() {
        pinned = true; hasNewMessageBelow = false; updateJumpButtonState()
        scrollToBottom(animated: !(lastAppearance?.reduceMotion ?? false)); reportReadingPositionNow()
    }

    private func scrollToBottom(animated: Bool) {
        guard let cv = collectionView, cv.bounds.height > 0, !orderedItems.isEmpty else { return }
        if animated {
            cv.layoutIfNeeded(); let target = maxY(cv)
            guard abs(cv.contentOffset.y - target) > 0.5 else { pendingJumpToBottom = false; return }
            pendingJumpToBottom = true; setOffsetInternally(CGPoint(x: 0, y: target), in: cv, animated: true); return
        }
        pendingJumpToBottom = false
        for _ in 0..<4 {
            cv.layoutIfNeeded(); let target = maxY(cv), delta = abs(cv.contentOffset.y - target)
            setOffsetInternally(CGPoint(x: 0, y: target), in: cv, animated: false)
            if delta < 0.5 { break }
        }
    }

    @discardableResult
    private func scrollToMessage(id: String, animated: Bool) -> Bool {
        guard let cv = collectionView, cv.bounds.height > 0,
              let idx = orderedItems.firstIndex(where: { $0.sourceMessageIDs.contains(id) }) else { return false }
        cv.layoutIfNeeded()
        guard let attrs = cv.layoutAttributesForItem(at: IndexPath(item: idx, section: 0)) else { return false }
        setOffsetInternally(CGPoint(x: 0, y: min(maxY(cv), max(minY(cv), attrs.frame.minY - cv.adjustedContentInset.top - 16))), in: cv, animated: animated)
        return true
    }

    private func applyEntryPlacementIfNeeded() {
        guard !entryPlaced, let cv = collectionView, cv.bounds.height > 0, !orderedItems.isEmpty, let snap = lastSnapshot else { return }
        cv.layoutIfNeeded(); let dest = lastScrollRequest?.destination ?? .entry
        if dest != .latest, let pos = snap.readingPosition, !pos.following, let anchor = pos.anchorID,
           let idx = orderedItems.firstIndex(where: { $0.anchorID == anchor || $0.sourceMessageIDs.contains(anchor) }),
           let attrs = cv.layoutAttributesForItem(at: IndexPath(item: idx, section: 0)) {
            setOffsetInternally(CGPoint(x: 0, y: min(maxY(cv), max(minY(cv), attrs.frame.minY - cv.adjustedContentInset.top - CGFloat(pos.anchorOffset)))), in: cv)
            pinned = false; entryPlaced = true; return
        }
        if dest != .latest, let unread = snap.firstUnreadMessageID, scrollToMessage(id: unread, animated: false) {
            pinned = false; entryPlaced = true; return
        }
        scrollToBottom(animated: false); pinned = true; entryPlaced = dest == .latest || snap.chatEntryReady
    }

    // MARK: - UIScrollViewDelegate

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        entryPlaced = true
        pendingJumpToBottom = false
        pendingHighlightItemID = nil
        highlightFallbackTask?.cancel(); highlightFallbackTask = nil
        pendingQuoteJumpID = nil; pendingQuoteJumpRemainingPages = 0
        activeSelectionTextView?.deactivateInPlaceSelection(); activeSelectionTextView = nil
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard internalScrollDepth == 0 else { return }
        let y = scrollView.contentOffset.y
        if (maxY(scrollView) - y) <= 12 { pinned = true; hasNewMessageBelow = false }
        else if y < lastContentOffsetY - 1 { pinned = false }
        lastContentOffsetY = y
        updateJumpButtonState(); scheduleReadingPositionReport(); scheduleLoadOlderIfNeeded(scrollView)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate: Bool) { if !willDecelerate { reportReadingPositionNow() } }
    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { reportReadingPositionNow() }
    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        if pendingJumpToBottom { pendingJumpToBottom = false; scrollToBottom(animated: false); pinned = true; hasNewMessageBelow = false }
        else if (maxY(scrollView) - scrollView.contentOffset.y) <= 12 { pinned = true; hasNewMessageBelow = false }
        if let targetID = pendingHighlightItemID {
            flashHighlightIfVisible(itemID: targetID)
        }
        updateJumpButtonState(); reportReadingPositionNow()
    }

    private func updateJumpButtonState() {
        guard let cv = collectionView, cv.bounds.height > 0 else { return }
        let visible = !pinned && (maxY(cv) - cv.contentOffset.y) > 120
        if !visible { hasNewMessageBelow = false }
        let b = AppLanguage.resourceBundle
        let next = ChatJumpButtonState(
            visible: visible, hasNew: visible && hasNewMessageBelow,
            label: hasNewMessageBelow ? String(localized: "新消息", bundle: b) : "",
            accessibilityLabel: hasNewMessageBelow ? String(localized: "有新消息，点击回到底部", bundle: b) : String(localized: "回到最新消息", bundle: b)
        )
        if next != lastJumpState { lastJumpState = next; surface?.onJumpStateChange?(next) }
    }

    private func scheduleLoadOlderIfNeeded(_ sv: UIScrollView) {
        loadOlderDebounceTask?.cancel(); loadOlderDebounceTask = nil
        guard let s = lastSnapshot, s.hasOlderMessages, !s.loadingOlderMessages, s.olderMessagesError == nil,
              !loadOlderInFlight, entryPlaced, !pinned, (sv.contentOffset.y - minY(sv)) <= 200 else { return }
        loadOlderDebounceTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard let self, let cv = self.collectionView, let snap = self.lastSnapshot,
                  snap.hasOlderMessages, !snap.loadingOlderMessages, !self.loadOlderInFlight, !self.pinned,
                  (cv.contentOffset.y - self.minY(cv)) <= 200 else { return }
            self.loadOlder()
        }
    }

    private func scheduleReadingPositionReport() {
        readingPositionTask?.cancel()
        readingPositionTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            self?.reportReadingPositionNow()
        }
    }

    private func reportReadingPositionNow() {
        readingPositionTask?.cancel(); readingPositionTask = nil
        guard lastAppearance?.active == true, entryPlaced, let cv = collectionView, cv.bounds.height > 0, let snap = lastSnapshot,
              let sessionUUID = UUID(uuidString: snap.sessionID) else { return }
        let top = cv.contentOffset.y + cv.adjustedContentInset.top, bot = cv.contentOffset.y + cv.bounds.height - cv.adjustedContentInset.bottom
        var anchorID: String?, anchorOffset: Double = 0, visibleIDs: [String] = [], seen: Set<String> = []
        for ip in cv.indexPathsForVisibleItems.sorted() where ip.item < orderedItems.count {
            guard let attrs = cv.layoutAttributesForItem(at: ip), attrs.frame.maxY > top, attrs.frame.minY < bot else { continue }
            let item = orderedItems[ip.item]
            if anchorID == nil, let a = item.anchorID { anchorID = a; anchorOffset = Double(attrs.frame.minY - top) }
            for mid in item.sourceMessageIDs where seen.insert(mid).inserted && visibleIDs.count < 500 { visibleIDs.append(mid) }
        }
        var pos = ChatReadingPosition(sessionID: sessionUUID, following: pinned, top: max(0, Double(cv.contentOffset.y - minY(cv))), anchorID: anchorID, anchorOffset: anchorOffset)
        pos.visibleMessageIDs = visibleIDs
        if pos.isValid { surface?.readingPosition(pos) }
    }

    // MARK: - Gestures & Direct Cell Actions

    @objc func dismissKeyboardOnDrag(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began: didDismissKeyboardForCurrentDrag = false
        case .changed:
            guard !didDismissKeyboardForCurrentDrag, activeSelectionTextView == nil else { return }
            let d = gesture.translation(in: collectionView)
            guard d.y > 16, d.y > abs(d.x) * 1.15 else { return }
            didDismissKeyboardForCurrentDrag = true
            if let fn = surface?.dismissKeyboard { fn() }
            else { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
        case .ended, .cancelled, .failed: didDismissKeyboardForCurrentDrag = false
        default: break
        }
    }

    @objc private func handleBackgroundTap(_ g: UITapGestureRecognizer) {
        guard let tv = activeSelectionTextView, g.state == .ended, !tv.bounds.insetBy(dx: -8, dy: -8).contains(g.location(in: tv)) else { return }
        tv.deactivateInPlaceSelection(); activeSelectionTextView = nil
    }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if let pan = g as? UIPanGestureRecognizer {
            guard activeSelectionTextView == nil else { return false }
            let v = pan.velocity(in: collectionView); return v.y > 0 && v.y > abs(v.x)
        }
        return activeSelectionTextView != nil
    }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    func openURL(_ url: URL) {
        switch url.scheme?.lowercased() {
        case "https", "http": if url.host != nil { surface?.open(url) }
        case "momoagent": if url.host == "source" || url.host == "memory" || url.host == "work" { surface?.open(url) }
        default: break
        }
    }
    func openWorkDetail(_ workID: String) {
        let trimmed = workID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        surface?.onOpenWorkDetail?(trimmed)
    }
    func regenerate(messageID: String) {
        guard let s = lastSnapshot, !s.busy, s.messages.contains(where: { $0.id == messageID && $0.role == "assistant" && $0.state != "streaming" }) else { return }
        surface?.regenerate(messageID)
    }
    func retryMessage(turnID: UUID) { surface?.retryMessage(turnID) }
    func cancelAttachmentUpload(id: UUID) { surface?.cancelAttachmentUpload(id) }
    var reduceMotion: Bool { lastAppearance?.reduceMotion ?? false }
    func performAttachmentAction(id: UUID, action: ChatAttachmentAction) {
        if let fn = surface?.attachmentAction { fn(id, action) } else { surface?.attachment(id) }
    }
    func openSystemAction(id: UUID) { surface?.systemAction(id) }
    func setFeedback(messageID: String, reaction: String?) { surface?.messageFeedback(messageID, reaction) }
    func reportMessage(messageID: String) { surface?.onReportMessage?(messageID) }
    func stageReply(_ reference: ChatReplyReference, focusComposer: Bool = false) {
        guard reference.isValid else { return }
        surface?.onReplyToMessage?(reference, focusComposer)
    }
    func requestComposerFocus() {
        surface?.onRequestComposerFocus?()
    }
    var spaceStore: SpaceStore? { surface?.spaceStore }
    func openSpace() { surface?.onOpenSpace?() }
    private func findQuotedItemIndex(for id: String) -> Int? {
        let matchingBubbleIndex = orderedItems.firstIndex { item in
            switch item {
            case .assistantBubble(let r):
                return ChatReplyReference.matchesMessageID(r.canonicalMessageID, target: id)
                    || ChatReplyReference.matchesMessageID(r.messageID, target: id)
            case .userTurn(let r):
                return ChatReplyReference.matchesMessageID(r.canonicalMessageID, target: id)
                    || ChatReplyReference.matchesMessageID(r.messageID, target: id)
            default:
                return false
            }
        }
        return matchingBubbleIndex ?? orderedItems.firstIndex { item in
            item.sourceMessageIDs.contains { ChatReplyReference.matchesMessageID($0, target: id) }
        }
    }

    func scrollToQuotedMessage(id: String, autoLoadOlder: Bool = true) {
        guard let cv = collectionView, cv.bounds.height > 0, !id.isEmpty else { return }
        guard let targetIdx = findQuotedItemIndex(for: id) else {
            if autoLoadOlder, let snap = lastSnapshot, snap.hasOlderMessages, snap.olderMessagesError == nil {
                pendingQuoteJumpID = id
                pendingQuoteJumpRemainingPages = 3
                if !snap.loadingOlderMessages && !loadOlderInFlight {
                    loadOlder()
                }
            }
            return
        }
        pendingQuoteJumpID = nil
        pendingQuoteJumpRemainingPages = 0
        let targetItemID = orderedItems[targetIdx].id
        let ip = IndexPath(item: targetIdx, section: 0)
        let reduceMotion = lastAppearance?.reduceMotion ?? false
        highlightFallbackTask?.cancel()
        highlightFallbackTask = nil
        cv.layoutIfNeeded()
        if let cell = cv.cellForItem(at: ip) as? NativeBubbleCell,
           let attrs = cv.layoutAttributesForItem(at: ip) {
            let visibleTop = cv.contentOffset.y + cv.adjustedContentInset.top
            let visibleBottom = cv.contentOffset.y + cv.bounds.height - cv.adjustedContentInset.bottom
            if attrs.frame.minY >= visibleTop + 8 && attrs.frame.maxY <= visibleBottom - 8 {
                pendingHighlightItemID = nil
                cell.flashQuoteHighlight(reduceMotion: reduceMotion)
                return
            }
        }
        pinned = false
        pendingJumpToBottom = false
        pendingHighlightItemID = targetItemID
        cv.scrollToItem(at: ip, at: .centeredVertically, animated: !reduceMotion)
        updateJumpButtonState()
        if reduceMotion {
            cv.layoutIfNeeded()
            flashHighlightIfVisible(itemID: targetItemID)
        } else {
            highlightFallbackTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(380)) } catch { return }
                guard let self, self.pendingHighlightItemID == targetItemID else { return }
                self.flashHighlightIfVisible(itemID: targetItemID)
            }
        }
    }
    private func flashHighlightIfVisible(itemID: String) {
        guard let cv = collectionView,
              let idx = orderedItems.firstIndex(where: { $0.id == itemID }) else {
            pendingHighlightItemID = nil
            return
        }
        pendingHighlightItemID = nil
        highlightFallbackTask?.cancel()
        highlightFallbackTask = nil
        if let cell = cv.cellForItem(at: IndexPath(item: idx, section: 0)) as? NativeBubbleCell {
            cell.flashQuoteHighlight(reduceMotion: lastAppearance?.reduceMotion ?? false)
        }
    }
    func submitChoiceDecision(_ req: ChatChoiceDecisionRequest) { surface?.choiceDecision(req) }
    func sendQuickReply(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty, t.utf8.count <= 16_384 { surface?.quickReply(t) }
    }
    func loadOlder() {
        guard let s = lastSnapshot, s.hasOlderMessages, !s.loadingOlderMessages, !loadOlderInFlight else { return }
        loadOlderInFlight = true; loadOlderGuardTask?.cancel()
        loadOlderGuardTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(2500)) } catch { return }
            self?.loadOlderInFlight = false
        }
        surface?.loadOlder?()
    }
    func didBeginTextSelection(in tv: SelectableChatTextView) {
        if activeSelectionTextView !== tv { activeSelectionTextView?.deactivateInPlaceSelection() }
        activeSelectionTextView = tv
    }
}
#endif

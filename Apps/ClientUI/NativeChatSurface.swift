#if os(iOS)
import SwiftUI
import UIKit
import MoMoAgentClient
import MoMoContracts

// MARK: - NativeChatCollectionView

@MainActor
final class NativeChatCollectionView: UICollectionView {
    var onBoundsReady: (() -> Void)?
    var onContentHeightChanged: (() -> Void)?
    private var lastLayoutSize: CGSize = .zero
    private var lastContentHeight: CGFloat = 0

    // Read-only transcript: never steal first responder from ComposerUITextView's IME session.
    override var canBecomeFirstResponder: Bool { false }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != lastLayoutSize, bounds.width > 0, bounds.height > 0 {
            lastLayoutSize = bounds.size
            onBoundsReady?()
        }
        if abs(contentSize.height - lastContentHeight) > 0.5, bounds.height > 0 {
            lastContentHeight = contentSize.height
            onContentHeightChanged?()
        }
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
    let retryMessage: (UUID) -> Void
    let quickReply: (String) -> Void
    let messageFeedback: (String, String?) -> Void
    let choiceDecision: (ChatChoiceDecisionRequest) -> Void
    let loadOlder: (() -> Void)?
    let dismissKeyboard: (() -> Void)?
    let onJumpStateChange: ((ChatJumpButtonState) -> Void)?

    func makeCoordinator() -> NativeChatCoordinator {
        NativeChatCoordinator()
    }

    func makeUIView(context: Context) -> NativeChatCollectionView {
        let layout = UICollectionViewCompositionalLayout { _, _ in
            let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1.0), heightDimension: .estimated(56))
            let item = NSCollectionLayoutItem(layoutSize: size)
            let group = NSCollectionLayoutGroup.vertical(layoutSize: size, subitems: [item])
            return NSCollectionLayoutSection(group: group)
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
        collectionView.accessibilityIdentifier = "assistant.transcript"
        if #available(iOS 26, *) {
            collectionView.contentInsetAdjustmentBehavior = .always
            collectionView.topEdgeEffect.style = .soft
            collectionView.bottomEdgeEffect.style = .soft
        } else {
            collectionView.contentInsetAdjustmentBehavior = .never
        }
        context.coordinator.attach(to: collectionView)
        sync(context.coordinator, collectionView: collectionView)
        return collectionView
    }

    func updateUIView(_ collectionView: NativeChatCollectionView, context: Context) {
        sync(context.coordinator, collectionView: collectionView)
    }

    static func dismantleUIView(_ collectionView: NativeChatCollectionView, coordinator: NativeChatCoordinator) {
        coordinator.detach()
    }

    private func sync(_ coordinator: NativeChatCoordinator, collectionView: NativeChatCollectionView) {
        coordinator.open = open
        coordinator.regenerate = regenerate
        coordinator.readingPosition = readingPosition
        coordinator.systemAction = systemAction
        coordinator.attachment = attachment
        coordinator.attachmentAction = attachmentAction
        coordinator.retryMessage = retryMessage
        coordinator.quickReply = quickReply
        coordinator.onMessageFeedback = messageFeedback
        coordinator.onChoiceDecision = choiceDecision
        coordinator.onLoadOlder = loadOlder
        coordinator.onDismissKeyboard = dismissKeyboard
        coordinator.onJumpStateChange = onJumpStateChange

        composerScroll?.setScrollView(collectionView)
        if let composerScroll {
            coordinator.setKeyboardBottomInset(composerScroll.bottomInset)
            composerScroll.onBottomInsetChange = { [weak coordinator] inset in
                coordinator?.setKeyboardBottomInset(inset)
            }
            composerScroll.onAnimatedJumpToBottom = { [weak coordinator] in
                coordinator?.jumpToBottomAnimated()
            }
        }

        coordinator.update(
            snapshot: snapshot,
            scrollRequest: scrollRequest,
            appearance: .init(
                dark: dark,
                reduceMotion: reduceMotion,
                scale: scale,
                headerInset: headerInset,
                baseBottomInset: baseBottomInset,
                active: active
            )
        )
    }
}

// MARK: - NativeChatCoordinator (Telegram-inspired Scroll & Diff Engine)

@MainActor
final class NativeChatCoordinator: NSObject, UICollectionViewDelegate, UIGestureRecognizerDelegate, NativeChatActionDelegate {
    struct Appearance: Equatable {
        let dark: Bool
        let reduceMotion: Bool
        let scale: CGFloat
        let headerInset: CGFloat
        let baseBottomInset: CGFloat
        let active: Bool
    }

    private struct LocalChoiceDecline {
        var declined = false
        var editingReason = false
        var draft = ""
        var savedReason = ""
    }

    weak var collectionView: NativeChatCollectionView?
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!

    var open: (URL) -> Void = { _ in }
    var regenerate: (String) -> Void = { _ in }
    var readingPosition: (ChatReadingPosition) -> Void = { _ in }
    var systemAction: (UUID) -> Void = { _ in }
    var attachment: (UUID) -> Void = { _ in }
    var attachmentAction: ((UUID, ChatAttachmentAction) -> Void)? = nil
    var retryMessage: (UUID) -> Void = { _ in }
    var quickReply: (String) -> Void = { _ in }
    var onMessageFeedback: (String, String?) -> Void = { _, _ in }
    var onChoiceDecision: (ChatChoiceDecisionRequest) -> Void = { _ in }
    var onLoadOlder: (() -> Void)?
    var onDismissKeyboard: (() -> Void)?
    var onJumpStateChange: ((ChatJumpButtonState) -> Void)?

    private var lastSnapshot: ChatRenderSnapshot?
    private var lastAppearance: Appearance?
    private var lastScrollRequest: ChatScrollRequest?
    private var lastAppliedDark: Bool?

    private var orderedItems: [NativeChatItem] = []
    private var itemsByID: [String: NativeChatItem] = [:]

    // Scroll & pinning state
    private var pinned = true
    private var entryPlaced = false
    private var hasUserScrolled = false
    private var lastFocusRequestID: String?
    private var hasNewMessageBelow = false
    private var lastJumpState: ChatJumpButtonState?
    private var lastContentOffsetY: CGFloat = 0
    private var internalScrollDepth = 0
    private var pendingJumpToBottom = false

    // Dynamic insets
    private var headerInset: CGFloat = 0
    private var baseBottomInset: CGFloat = 0
    private var keyboardBottomInset: CGFloat = 0

    // Pagination & reading position debounce
    private var loadOlderInFlight = false
    private var loadOlderDebounceTask: Task<Void, Never>?
    private var loadOlderGuardTask: Task<Void, Never>?
    private var readingPositionTask: Task<Void, Never>?

    // Interactive UI state preserved across snapshot updates
    private var processExpandedOverrides: [String: Bool] = [:]
    private var stepExpandedOverrides: [String: Bool] = [:]
    private var localChoiceSelections: [String: Set<Int>] = [:]
    private var localChoiceDeclines: [String: LocalChoiceDecline] = [:]
    private weak var activeSelectionTextView: SelectableChatTextView?
    private var didDismissKeyboardForCurrentDrag = false

    func attach(to cv: NativeChatCollectionView) {
        collectionView = cv
        cv.delegate = self

        cv.register(NativeHistoryLoaderCell.self, forCellWithReuseIdentifier: NativeHistoryLoaderCell.reuseID)
        cv.register(NativeTimestampCell.self, forCellWithReuseIdentifier: NativeTimestampCell.reuseID)
        cv.register(NativeSystemNoticeCell.self, forCellWithReuseIdentifier: NativeSystemNoticeCell.reuseID)
        cv.register(NativeUserTurnCell.self, forCellWithReuseIdentifier: NativeUserTurnCell.reuseID)
        cv.register(NativeProcessCell.self, forCellWithReuseIdentifier: NativeProcessCell.reuseID)
        cv.register(NativeAssistantBubbleCell.self, forCellWithReuseIdentifier: NativeAssistantBubbleCell.reuseID)
        cv.register(NativeAssistantAttachmentCell.self, forCellWithReuseIdentifier: NativeAssistantAttachmentCell.reuseID)
        cv.register(NativeTypingCell.self, forCellWithReuseIdentifier: NativeTypingCell.reuseID)

        dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: cv) { [weak self] cv, indexPath, itemID in
            guard let self, let item = self.itemsByID[itemID] else { return UICollectionViewCell() }
            let dark = self.lastAppearance?.dark ?? false
            let scale = self.lastAppearance?.scale ?? 1.0
            let reduceMotion = self.lastAppearance?.reduceMotion ?? false
            let active = self.lastAppearance?.active ?? true
            switch item {
            case .historyLoader(let row):
                let cell = cv.dequeueReusableCell(withReuseIdentifier: NativeHistoryLoaderCell.reuseID, for: indexPath) as! NativeHistoryLoaderCell
                cell.configure(row, dark: dark) { [weak self] in self?.chatLoadOlder() }
                return cell
            case .timestamp(let row):
                let cell = cv.dequeueReusableCell(withReuseIdentifier: NativeTimestampCell.reuseID, for: indexPath) as! NativeTimestampCell
                cell.configure(row, dark: dark, scale: scale)
                return cell
            case .systemNotice(let row):
                let cell = cv.dequeueReusableCell(withReuseIdentifier: NativeSystemNoticeCell.reuseID, for: indexPath) as! NativeSystemNoticeCell
                cell.configure(row, dark: dark, scale: scale)
                return cell
            case .userTurn(let row):
                let cell = cv.dequeueReusableCell(withReuseIdentifier: NativeUserTurnCell.reuseID, for: indexPath) as! NativeUserTurnCell
                cell.configure(row, dark: dark, scale: scale, delegate: self)
                return cell
            case .assistantProcess(let row):
                let cell = cv.dequeueReusableCell(withReuseIdentifier: NativeProcessCell.reuseID, for: indexPath) as! NativeProcessCell
                cell.configure(row, dark: dark, scale: scale, delegate: self)
                return cell
            case .assistantBubble(let row):
                let cell = cv.dequeueReusableCell(withReuseIdentifier: NativeAssistantBubbleCell.reuseID, for: indexPath) as! NativeAssistantBubbleCell
                cell.configure(row, dark: dark, scale: scale, delegate: self)
                return cell
            case .assistantAttachment(let row):
                let cell = cv.dequeueReusableCell(withReuseIdentifier: NativeAssistantAttachmentCell.reuseID, for: indexPath) as! NativeAssistantAttachmentCell
                cell.configure(row, dark: dark, scale: scale, delegate: self)
                return cell
            case .typing(let row):
                let cell = cv.dequeueReusableCell(withReuseIdentifier: NativeTypingCell.reuseID, for: indexPath) as! NativeTypingCell
                cell.configure(row, dark: dark, reduceMotion: reduceMotion, active: active, scale: scale)
                return cell
            }
        }

        // Single-shot downward drag keyboard dismissal (matches iOS 26 / WeType IME contract)
        let dismissPan = UIPanGestureRecognizer(target: self, action: #selector(dismissKeyboardOnDrag(_:)))
        dismissPan.delegate = self
        dismissPan.cancelsTouchesInView = false
        cv.addGestureRecognizer(dismissPan)

        // Tap outside active selection dismisses in-place UITextView selection
        let dismissSelTap = UITapGestureRecognizer(target: self, action: #selector(handleBackgroundTap(_:)))
        dismissSelTap.cancelsTouchesInView = false
        dismissSelTap.delegate = self
        cv.addGestureRecognizer(dismissSelTap)

        cv.onBoundsReady = { [weak self] in
            guard let self else { return }
            self.applyEntryPlacementIfNeeded()
            if self.pinned && self.entryPlaced && !self.isUserInteracting && !self.pendingJumpToBottom {
                self.scrollToBottom(animated: false)
            }
            self.updateJumpButtonState()
        }

        cv.onContentHeightChanged = { [weak self] in
            guard let self, self.internalScrollDepth == 0 else { return }
            if self.pinned && self.entryPlaced && !self.isUserInteracting && !self.pendingJumpToBottom {
                self.scrollToBottom(animated: false)
            }
            self.updateJumpButtonState()
        }
    }

    func detach() {
        loadOlderDebounceTask?.cancel(); loadOlderDebounceTask = nil
        loadOlderGuardTask?.cancel(); loadOlderGuardTask = nil
        readingPositionTask?.cancel(); readingPositionTask = nil
        activeSelectionTextView?.deactivateInPlaceSelection()
        activeSelectionTextView = nil
        onJumpStateChange?(.hidden)
        collectionView?.onBoundsReady = nil
        collectionView?.onContentHeightChanged = nil
        collectionView?.delegate = nil
        collectionView = nil
    }

    func setKeyboardBottomInset(_ inset: CGFloat) {
        let clamped = max(0, inset.rounded())
        guard abs(keyboardBottomInset - clamped) > 0.5 else { return }
        keyboardBottomInset = clamped
        applyInsets(preserveBottomPin: pinned)
    }

    func jumpToBottomAnimated() {
        pinned = true
        hasNewMessageBelow = false
        updateJumpButtonState()
        scrollToBottom(animated: !(lastAppearance?.reduceMotion ?? false))
        reportReadingPositionNow()
    }

    func update(snapshot: ChatRenderSnapshot, scrollRequest: ChatScrollRequest, appearance: Appearance) {
        let appearanceChanged = lastAppearance != appearance
        let requestChanged = lastScrollRequest != scrollRequest
        let sessionChanged = lastSnapshot?.sessionID != snapshot.sessionID
        let snapshotChanged = lastSnapshot.map { !snapshot.isSameSessionRenderEquivalent(to: $0) } ?? true

        if appearanceChanged {
            applyAppearance(appearance)
            lastAppearance = appearance
        }
        if !snapshotChanged && !requestChanged && !appearanceChanged {
            return
        }

        if sessionChanged {
            activeSelectionTextView?.deactivateInPlaceSelection()
            activeSelectionTextView = nil
            entryPlaced = false
            pinned = true
            hasUserScrolled = false
            hasNewMessageBelow = false
            lastFocusRequestID = nil
            processExpandedOverrides.removeAll()
            stepExpandedOverrides.removeAll()
            localChoiceSelections.removeAll()
            localChoiceDeclines.removeAll()
            loadOlderInFlight = false
        }

        if !snapshot.loadingOlderMessages {
            loadOlderInFlight = false
            loadOlderGuardTask?.cancel(); loadOlderGuardTask = nil
        }

        let prevItems = orderedItems
        let prevByID = itemsByID
        let newItems = NativeChatModel.buildItems(from: snapshot)
        let newByID = Dictionary(uniqueKeysWithValues: newItems.map { ($0.id, $0) })

        // Detect prepend (older history page inserted at top)
        let prependAnchor = detectPrependAnchor(oldItems: prevItems, newItems: newItems)
        let appendedNewAssistant = !sessionChanged && entryPlaced && prependAnchor == nil
            && hasNewAssistantContent(oldItems: prevItems, newItems: newItems)

        lastSnapshot = snapshot
        lastScrollRequest = scrollRequest
        orderedItems = newItems
        itemsByID = newByID

        applyDataSourceDiff(
            oldItems: prevItems,
            oldByID: prevByID,
            newItems: newItems,
            forceReconfigureAll: appearanceChanged && !prevItems.isEmpty,
            prependAnchor: prependAnchor
        )

        // Handle explicit focus notification
        if let focus = snapshot.focus, focus.requestID != lastFocusRequestID {
            if scrollToMessage(id: focus.messageID, animated: entryPlaced && !appearance.reduceMotion) {
                lastFocusRequestID = focus.requestID
                entryPlaced = true
                pinned = false
            }
        } else if requestChanged && scrollRequest.destination == .latest && snapshot.focus == nil {
            pinned = true
            hasNewMessageBelow = false
            entryPlaced = true
            scrollToBottom(animated: false)
        } else if !entryPlaced {
            if requestChanged && scrollRequest.destination == .entry { entryPlaced = false }
            applyEntryPlacementIfNeeded()
        } else if prependAnchor != nil {
            // Anchor already preserved in applyDataSourceDiff
        } else if pinned && !isUserInteracting {
            scrollToBottom(animated: false)
        } else if appendedNewAssistant && !pinned {
            hasNewMessageBelow = true
        }

        updateJumpButtonState()
    }

    // MARK: - Diff & Zero-Jump Prepend

    private struct PrependAnchor {
        let itemID: String
        let offsetFromViewportTop: CGFloat
    }

    private func detectPrependAnchor(oldItems: [NativeChatItem], newItems: [NativeChatItem]) -> PrependAnchor? {
        guard let cv = collectionView, cv.bounds.height > 0, !oldItems.isEmpty else { return nil }
        guard let firstOldContent = oldItems.first(where: { !$0.sourceMessageIDs.isEmpty }),
              let oldIdx = oldItems.firstIndex(where: { $0.id == firstOldContent.id }),
              let newIdx = newItems.firstIndex(where: { $0.id == firstOldContent.id }),
              newIdx > oldIdx else { return nil }

        // Pick the topmost currently visible content cell as anchor
        let visiblePaths = cv.indexPathsForVisibleItems.sorted()
        for ip in visiblePaths {
            guard ip.item < oldItems.count else { continue }
            let item = oldItems[ip.item]
            if item.id == "__history_loader__" { continue }
            if let attrs = cv.layoutAttributesForItem(at: ip) {
                return PrependAnchor(itemID: item.id, offsetFromViewportTop: attrs.frame.minY - cv.contentOffset.y)
            }
        }
        return nil
    }

    private func hasNewAssistantContent(oldItems: [NativeChatItem], newItems: [NativeChatItem]) -> Bool {
        let oldCount = oldItems.filter { if case .assistantBubble = $0 { return true }; return false }.count
        let newCount = newItems.filter { if case .assistantBubble = $0 { return true }; return false }.count
        if newCount > oldCount { return true }
        if case .assistantBubble(let oldLast) = oldItems.last(where: { if case .assistantBubble = $0 { return true }; return false }),
           case .assistantBubble(let newLast) = newItems.last(where: { if case .assistantBubble = $0 { return true }; return false }),
           oldLast.id == newLast.id, newLast.markdown.count > oldLast.markdown.count {
            return true
        }
        return false
    }

    private func applyDataSourceDiff(
        oldItems: [NativeChatItem],
        oldByID: [String: NativeChatItem],
        newItems: [NativeChatItem],
        forceReconfigureAll: Bool,
        prependAnchor: PrependAnchor?
    ) {
        guard let cv = collectionView else { return }
        let oldIDs = oldItems.map(\.id)
        let newIDs = newItems.map(\.id)

        if oldIDs == newIDs {
            let changedIDs = forceReconfigureAll
                ? newIDs
                : newItems.compactMap { item in oldByID[item.id] == item ? nil : item.id }
            if !changedIDs.isEmpty {
                var snap = dataSource.snapshot()
                snap.reconfigureItems(changedIDs)
                UIView.performWithoutAnimation {
                    dataSource.apply(snap, animatingDifferences: false)
                }
            }
            return
        }

        var snap = NSDiffableDataSourceSnapshot<Int, String>()
        snap.appendSections([0])
        snap.appendItems(newIDs, toSection: 0)
        let survivingChanged: [String] = {
            let oldSet = Set(oldIDs)
            return newItems.compactMap { item in
                guard oldSet.contains(item.id) else { return nil }
                return (forceReconfigureAll || oldByID[item.id] != item) ? item.id : nil
            }
        }()
        if !survivingChanged.isEmpty {
            snap.reconfigureItems(survivingChanged)
        }

        UIView.performWithoutAnimation {
            dataSource.apply(snap, animatingDifferences: false)
            if let anchor = prependAnchor,
               let newIdx = newIDs.firstIndex(of: anchor.itemID) {
                let ip = IndexPath(item: newIdx, section: 0)
                // Reconcile self-sizing cells materialized around the restored viewport (up to 3 passes).
                for _ in 0..<3 {
                    cv.layoutIfNeeded()
                    guard let attrs = cv.layoutAttributesForItem(at: ip) else { break }
                    let targetY = max(minContentOffsetY(cv), attrs.frame.minY - anchor.offsetFromViewportTop)
                    let delta = abs(cv.contentOffset.y - targetY)
                    setOffsetInternally(CGPoint(x: 0, y: targetY), in: cv)
                    if delta < 0.5 { break }
                }
            }
        }
    }

    // MARK: - Appearance & Insets

    private func applyAppearance(_ appearance: Appearance) {
        guard let cv = collectionView else { return }
        if lastAppliedDark != appearance.dark {
            lastAppliedDark = appearance.dark
            cv.overrideUserInterfaceStyle = appearance.dark ? .dark : .light
            cv.backgroundColor = NativeChatPalette.canvas(dark: appearance.dark)
            cv.tintColor = .systemBlue
        }
        let insetsChanged = abs(headerInset - appearance.headerInset) > 0.5 || abs(baseBottomInset - appearance.baseBottomInset) > 0.5
        headerInset = appearance.headerInset
        baseBottomInset = appearance.baseBottomInset
        if insetsChanged {
            applyInsets(preserveBottomPin: pinned)
        }
        if !appearance.active {
            activeSelectionTextView?.deactivateInPlaceSelection()
            activeSelectionTextView = nil
            reportReadingPositionNow()
        }
    }

    private func applyInsets(preserveBottomPin: Bool) {
        guard let cv = collectionView else { return }
        let top = max(0, headerInset.rounded()) + 12
        let bottom = max(0, (baseBottomInset + keyboardBottomInset).rounded()) + 16
        let next = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
        guard cv.contentInset != next else { return }
        cv.contentInset = next
        cv.verticalScrollIndicatorInsets = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
        if preserveBottomPin && entryPlaced && !isUserInteracting {
            scrollToBottom(animated: false)
        }
    }

    // MARK: - Scroll Math & Entry Placement

    private var isUserInteracting: Bool {
        guard let cv = collectionView else { return false }
        return cv.isTracking || cv.isDragging || cv.isDecelerating
    }

    private func minContentOffsetY(_ cv: UIScrollView) -> CGFloat {
        -cv.adjustedContentInset.top
    }

    private func maxContentOffsetY(_ cv: UIScrollView) -> CGFloat {
        let minY = minContentOffsetY(cv)
        return max(minY, cv.contentSize.height + cv.adjustedContentInset.bottom - cv.bounds.height)
    }

    private func setOffsetInternally(_ point: CGPoint, in cv: UIScrollView, animated: Bool = false) {
        internalScrollDepth += 1
        defer { internalScrollDepth -= 1 }
        cv.setContentOffset(point, animated: animated)
        lastContentOffsetY = point.y
    }

    private func scrollToBottom(animated: Bool) {
        guard let cv = collectionView, cv.bounds.height > 0, !orderedItems.isEmpty else { return }
        if animated {
            cv.layoutIfNeeded()
            let targetY = maxContentOffsetY(cv)
            if abs(cv.contentOffset.y - targetY) <= 0.5 {
                pendingJumpToBottom = false
                return
            }
            pendingJumpToBottom = true
            setOffsetInternally(CGPoint(x: 0, y: targetY), in: cv, animated: true)
            return
        }
        pendingJumpToBottom = false
        // Self-sizing compositional layout updates contentSize as bottom cells materialize;
        // converge in up to 4 layout passes so cold start and streaming land flush at bottom.
        for _ in 0..<4 {
            cv.layoutIfNeeded()
            let targetY = maxContentOffsetY(cv)
            let delta = abs(cv.contentOffset.y - targetY)
            setOffsetInternally(CGPoint(x: 0, y: targetY), in: cv, animated: false)
            if delta < 0.5 { break }
        }
    }

    @discardableResult
    private func scrollToMessage(id messageID: String, animated: Bool) -> Bool {
        guard let cv = collectionView, cv.bounds.height > 0,
              let idx = orderedItems.firstIndex(where: { $0.sourceMessageIDs.contains(messageID) }) else { return false }
        cv.layoutIfNeeded()
        let ip = IndexPath(item: idx, section: 0)
        if let attrs = cv.layoutAttributesForItem(at: ip) {
            let minY = minContentOffsetY(cv)
            let maxY = maxContentOffsetY(cv)
            let target = min(maxY, max(minY, attrs.frame.minY - cv.adjustedContentInset.top - 16))
            setOffsetInternally(CGPoint(x: 0, y: target), in: cv, animated: animated)
            return true
        }
        return false
    }

    private func applyEntryPlacementIfNeeded() {
        guard !entryPlaced, let cv = collectionView, cv.bounds.height > 0, !orderedItems.isEmpty, let snapshot = lastSnapshot else { return }
        cv.layoutIfNeeded()
        let dest = lastScrollRequest?.destination ?? .entry

        if dest != .latest,
           let pos = snapshot.readingPosition,
           !pos.following,
           let anchor = pos.anchorID,
           let idx = orderedItems.firstIndex(where: { $0.anchorID == anchor || $0.sourceMessageIDs.contains(anchor) }) {
            let ip = IndexPath(item: idx, section: 0)
            if let attrs = cv.layoutAttributesForItem(at: ip) {
                let minY = minContentOffsetY(cv)
                let maxY = maxContentOffsetY(cv)
                let target = min(maxY, max(minY, attrs.frame.minY - cv.adjustedContentInset.top - CGFloat(pos.anchorOffset)))
                setOffsetInternally(CGPoint(x: 0, y: target), in: cv)
                pinned = false
                entryPlaced = true
                return
            }
        }

        if dest != .latest, let unread = snapshot.firstUnreadMessageID, scrollToMessage(id: unread, animated: false) {
            pinned = false
            entryPlaced = true
            return
        }

        scrollToBottom(animated: false)
        pinned = true
        entryPlaced = (dest == .latest) || snapshot.chatEntryReady
    }

    // MARK: - UIScrollViewDelegate

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        hasUserScrolled = true
        pendingJumpToBottom = false
        activeSelectionTextView?.deactivateInPlaceSelection()
        activeSelectionTextView = nil
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard internalScrollDepth == 0 else { return }
        let y = scrollView.contentOffset.y
        let maxY = maxContentOffsetY(scrollView)
        let nearBottom = (maxY - y) <= 12

        if nearBottom {
            pinned = true
            hasNewMessageBelow = false
        } else if y < lastContentOffsetY - 1 {
            pinned = false
        }
        lastContentOffsetY = y

        updateJumpButtonState()
        scheduleReadingPositionReport()
        scheduleLoadOlderIfNeeded(scrollView)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { reportReadingPositionNow() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        reportReadingPositionNow()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        if pendingJumpToBottom {
            pendingJumpToBottom = false
            scrollToBottom(animated: false)
            pinned = true
            hasNewMessageBelow = false
        } else {
            let maxY = maxContentOffsetY(scrollView)
            if (maxY - scrollView.contentOffset.y) <= 12 {
                pinned = true
                hasNewMessageBelow = false
            }
        }
        updateJumpButtonState()
        reportReadingPositionNow()
    }

    private func updateJumpButtonState() {
        guard let cv = collectionView, cv.bounds.height > 0 else { return }
        let dist = maxContentOffsetY(cv) - cv.contentOffset.y
        let visible = !pinned && dist > 120
        if !visible { hasNewMessageBelow = false }
        let b = AppLanguage.resourceBundle
        let label = hasNewMessageBelow ? String(localized: "新消息", bundle: b) : ""
        let aria = hasNewMessageBelow ? String(localized: "有新消息，点击回到底部", bundle: b) : String(localized: "回到最新消息", bundle: b)
        let next = ChatJumpButtonState(visible: visible, hasNew: visible && hasNewMessageBelow, label: label, accessibilityLabel: aria)
        if next != lastJumpState {
            lastJumpState = next
            onJumpStateChange?(next)
        }
    }

    private func scheduleLoadOlderIfNeeded(_ scrollView: UIScrollView) {
        loadOlderDebounceTask?.cancel(); loadOlderDebounceTask = nil
        guard let snapshot = lastSnapshot,
              snapshot.hasOlderMessages, !snapshot.loadingOlderMessages, snapshot.olderMessagesError == nil,
              !loadOlderInFlight, entryPlaced, !pinned else { return }
        let distFromTop = scrollView.contentOffset.y - minContentOffsetY(scrollView)
        guard distFromTop <= 200 else { return }
        loadOlderDebounceTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard let self, let cv = self.collectionView, let snap = self.lastSnapshot,
                  snap.hasOlderMessages, !snap.loadingOlderMessages, !self.loadOlderInFlight, !self.pinned else { return }
            if (cv.contentOffset.y - self.minContentOffsetY(cv)) <= 200 {
                self.chatLoadOlder()
            }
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
        guard lastAppearance?.active == true,
              let cv = collectionView,
              let snapshot = lastSnapshot,
              let sessionUUID = UUID(uuidString: snapshot.sessionID) else { return }

        let visibleTop = cv.contentOffset.y + cv.adjustedContentInset.top
        let visibleBottom = cv.contentOffset.y + cv.bounds.height - cv.adjustedContentInset.bottom
        var anchorID: String?
        var anchorOffset: Double = 0
        var visibleMessageIDs: [String] = []
        var seen: Set<String> = []

        for ip in cv.indexPathsForVisibleItems.sorted() {
            guard ip.item < orderedItems.count, let attrs = cv.layoutAttributesForItem(at: ip) else { continue }
            guard attrs.frame.maxY > visibleTop, attrs.frame.minY < visibleBottom else { continue }
            let item = orderedItems[ip.item]
            if anchorID == nil, let a = item.anchorID {
                anchorID = a
                anchorOffset = Double(attrs.frame.minY - visibleTop)
            }
            for mid in item.sourceMessageIDs where !seen.contains(mid) && visibleMessageIDs.count < 500 {
                seen.insert(mid)
                visibleMessageIDs.append(mid)
            }
        }

        let topVal = max(0, Double(cv.contentOffset.y - minContentOffsetY(cv)))
        var pos = ChatReadingPosition(
            sessionID: sessionUUID,
            following: pinned,
            top: topVal,
            anchorID: anchorID,
            anchorOffset: anchorOffset
        )
        pos.visibleMessageIDs = visibleMessageIDs
        if pos.isValid { readingPosition(pos) }
    }

    // MARK: - Gestures (Keyboard Drag Dismissal & Selection Dismissal)

    @objc func dismissKeyboardOnDrag(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            didDismissKeyboardForCurrentDrag = false
        case .changed:
            guard !didDismissKeyboardForCurrentDrag, activeSelectionTextView == nil else { return }
            let delta = gesture.translation(in: collectionView)
            guard delta.y > 16, delta.y > abs(delta.x) * 1.15 else { return }
            didDismissKeyboardForCurrentDrag = true
            if let onDismissKeyboard {
                onDismissKeyboard()
            } else {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            }
        case .ended, .cancelled, .failed:
            didDismissKeyboardForCurrentDrag = false
        default:
            break
        }
    }

    @objc private func handleBackgroundTap(_ gesture: UITapGestureRecognizer) {
        guard let activeTV = activeSelectionTextView, gesture.state == .ended else { return }
        let pt = gesture.location(in: activeTV)
        if !activeTV.bounds.insetBy(dx: -8, dy: -8).contains(pt) {
            activeTV.deactivateInPlaceSelection()
            activeSelectionTextView = nil
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if let pan = gestureRecognizer as? UIPanGestureRecognizer {
            guard activeSelectionTextView == nil else { return false }
            let velocity = pan.velocity(in: collectionView)
            return velocity.y > 0 && velocity.y > abs(velocity.x)
        }
        return activeSelectionTextView != nil
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }

    // MARK: - NativeChatActionDelegate

    func chatOpenURL(_ url: URL) {
        switch url.scheme?.lowercased() {
        case "https", "http": if url.host != nil { open(url) }
        case "momoagent": if url.host == "source" || url.host == "memory" { open(url) }
        default: break
        }
    }

    func chatCopyText(_ text: String) {
        UIPasteboard.general.string = text
    }

    func chatRegenerate(messageID: String) {
        guard let snapshot = lastSnapshot, !snapshot.busy,
              snapshot.messages.contains(where: { $0.id == messageID && $0.role == "assistant" && $0.state != "streaming" }) else { return }
        regenerate(messageID)
    }

    func chatRetryMessage(turnID: UUID) {
        retryMessage(turnID)
    }

    func chatOpenAttachment(id: UUID) {
        if let attachmentAction {
            attachmentAction(id, .preview)
        } else {
            attachment(id)
        }
    }

    func chatPerformAttachmentAction(id: UUID, action: ChatAttachmentAction) {
        if let attachmentAction {
            attachmentAction(id, action)
        } else {
            attachment(id)
        }
    }

    func chatOpenSystemAction(id: UUID) {
        systemAction(id)
    }

    func chatSendQuickReply(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 16_384 else { return }
        quickReply(trimmed)
    }

    func chatSetMessageFeedback(messageID: String, reaction: String?) {
        onMessageFeedback(messageID, reaction)
    }

    func chatSubmitChoiceDecision(_ request: ChatChoiceDecisionRequest) {
        onChoiceDecision(request)
    }

    func chatLoadOlder() {
        guard let snapshot = lastSnapshot, snapshot.hasOlderMessages, !snapshot.loadingOlderMessages, !loadOlderInFlight else { return }
        loadOlderInFlight = true
        loadOlderGuardTask?.cancel()
        loadOlderGuardTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(2500)) } catch { return }
            self?.loadOlderInFlight = false
        }
        onLoadOlder?()
    }

    func chatDidBeginTextSelection(in textView: SelectableChatTextView) {
        if activeSelectionTextView !== textView {
            activeSelectionTextView?.deactivateInPlaceSelection()
        }
        activeSelectionTextView = textView
    }

    func chatRequestLayoutUpdate(for cell: UICollectionViewCell) {
        guard let cv = collectionView else { return }
        UIView.performWithoutAnimation {
            cv.collectionViewLayout.invalidateLayout()
        }
    }

    func chatIsProcessExpanded(id: String, defaultOpen: Bool) -> Bool {
        processExpandedOverrides[id] ?? defaultOpen
    }

    func chatToggleProcessExpanded(id: String, currentOpen: Bool) {
        processExpandedOverrides[id] = !currentOpen
    }

    func chatIsStepExpanded(id: String, defaultOpen: Bool) -> Bool {
        stepExpandedOverrides[id] ?? defaultOpen
    }

    func chatToggleStepExpanded(id: String, currentOpen: Bool) {
        stepExpandedOverrides[id] = !currentOpen
    }

    func chatLocalChoiceSelection(stateKey: String) -> Set<Int> {
        localChoiceSelections[stateKey] ?? []
    }

    func chatSetLocalChoiceSelection(stateKey: String, indices: Set<Int>) {
        localChoiceSelections[stateKey] = indices
    }

    func chatLocalChoiceDeclined(stateKey: String) -> (declined: Bool, editingReason: Bool, draft: String, savedReason: String) {
        let s = localChoiceDeclines[stateKey] ?? LocalChoiceDecline()
        return (s.declined, s.editingReason, s.draft, s.savedReason)
    }

    func chatUpdateLocalChoiceDeclined(stateKey: String, declined: Bool?, editingReason: Bool?, draft: String?, savedReason: String?) {
        var s = localChoiceDeclines[stateKey] ?? LocalChoiceDecline()
        if let declined { s.declined = declined }
        if let editingReason { s.editingReason = editingReason }
        if let draft { s.draft = draft }
        if let savedReason { s.savedReason = savedReason }
        localChoiceDeclines[stateKey] = s
    }
}
#endif

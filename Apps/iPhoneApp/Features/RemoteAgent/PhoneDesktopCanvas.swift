import SwiftUI
import UIKit
import MoMoAgentClient
@preconcurrency import WebRTC

enum DesktopInputMode: String, Equatable {
    case direct
    case trackpad
}

/// Native zooming, keyboard-safe viewport panning, and direct/trackpad hit testing
/// keep pointer coordinates in image space without shrinking the desktop when typing.
struct PhoneDesktopCanvas: UIViewRepresentable {
    let track: RTCVideoTrack
    let size: CGSize
    let controlling: Bool
    var inputMode: DesktopInputMode = .direct
    var resetZoomToken: Int = 0
    var onZoomChange: ((CGFloat) -> Void)? = nil
    var onTappedWhileNotControlling: (() -> Void)? = nil
    let send: (DesktopInput) -> Void

    func makeUIView(context: Context) -> RemoteScrollView {
        let view = RemoteScrollView()
        view.onLayout = { [weak coordinator = context.coordinator] view in coordinator?.layout(in: view) }
        view.delegate = context.coordinator
        view.minimumZoomScale = 1
        view.maximumZoomScale = 6
        view.showsHorizontalScrollIndicator = false
        view.showsVerticalScrollIndicator = false
        view.delaysContentTouches = false
        view.bouncesZoom = true
        view.clipsToBounds = true
        view.layer.cornerRadius = 10
        let picture = context.coordinator.picture
        picture.contentMode = .scaleAspectFit
        picture.isUserInteractionEnabled = true
        picture.accessibilityIdentifier = "desktop.preview"
        picture.accessibilityLabel = String(localized: "电脑桌面，轻点点击，长按右键，放大后单指拖动画布，双指滚动，捏合缩放")
        picture.isAccessibilityElement = true
        picture.accessibilityTraits = .image
        picture.onTap = { [weak coordinator = context.coordinator] point, count in
            coordinator?.tap(at: point, count: count)
        }
        view.addSubview(picture)
        context.coordinator.attach(to: view)
        return view
    }

    func updateUIView(_ view: RemoteScrollView, context: Context) {
        let previous = context.coordinator.parent
        if previous.controlling && !controlling {
            context.coordinator.cancelDrag()
        }
        if previous.inputMode != inputMode {
            context.coordinator.cancelDrag()
        }
        context.coordinator.parent = self
        context.coordinator.attachTrack(track)
        context.coordinator.updateCursorVisibility()
        if previous.resetZoomToken != resetZoomToken {
            context.coordinator.resetZoom(in: view)
        }
        context.coordinator.updateGestureEnablement(in: view)
        context.coordinator.layout(in: view)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    static func dismantleUIView(_ view: RemoteScrollView, coordinator: Coordinator) {
        coordinator.cancelDrag()
        coordinator.detachTrack()
        coordinator.stopObservingKeyboard()
    }

    final class RemoteScrollView: UIScrollView {
        var onLayout: ((UIScrollView) -> Void)?
        override func layoutSubviews() {
            super.layoutSubviews()
            onLayout?(self)
        }
    }

    final class RemoteImageView: UIView {
        let video = RTCMTLVideoView()
        let cursorIndicator = UIView()
        override init(frame: CGRect) {
            super.init(frame: frame)
            video.videoContentMode = .scaleAspectFit
            video.isUserInteractionEnabled = false
            addSubview(video)

            cursorIndicator.frame = CGRect(x: 0, y: 0, width: 18, height: 18)
            cursorIndicator.layer.cornerRadius = 9
            cursorIndicator.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.28)
            cursorIndicator.layer.borderColor = UIColor.white.cgColor
            cursorIndicator.layer.borderWidth = 2
            cursorIndicator.layer.shadowColor = UIColor.black.cgColor
            cursorIndicator.layer.shadowOpacity = 0.45
            cursorIndicator.layer.shadowRadius = 3
            cursorIndicator.layer.shadowOffset = .zero
            cursorIndicator.isUserInteractionEnabled = false
            cursorIndicator.isHidden = true
            addSubview(cursorIndicator)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func layoutSubviews() {
            super.layoutSubviews()
            video.frame = bounds
        }
        var onTap: ((CGPoint, Int) -> Void)?
        var touchStart: CGPoint?
        private var hadMultipleTouches = false

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            let total = event?.allTouches?.count ?? touches.count
            if total > 1 {
                hadMultipleTouches = true
                touchStart = nil
            } else if !hadMultipleTouches {
                touchStart = touches.first?.location(in: self)
            }
            super.touchesBegan(touches, with: event)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            let remaining = (event?.allTouches ?? touches).filter { $0.phase != .ended && $0.phase != .cancelled }
            defer { if remaining.isEmpty { hadMultipleTouches = false } }
            guard !hadMultipleTouches, touches.count == 1, event?.allTouches?.count == 1, let touch = touches.first else {
                super.touchesEnded(touches, with: event)
                return
            }
            let location = touch.location(in: self)
            if let start = touchStart, hypot(location.x - start.x, location.y - start.y) > 14 {
                super.touchesEnded(touches, with: event)
                return
            }
            onTap?(location, touch.tapCount)
            super.touchesEnded(touches, with: event)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            let remaining = (event?.allTouches ?? touches).filter { $0.phase != .ended && $0.phase != .cancelled }
            if remaining.isEmpty { hadMultipleTouches = false; touchStart = nil }
            super.touchesCancelled(touches, with: event)
        }

        func showTapRipple(at point: CGPoint, secondary: Bool = false) {
            let ring = UIView(frame: CGRect(x: point.x - 10, y: point.y - 10, width: 20, height: 20))
            ring.layer.cornerRadius = 10
            ring.layer.borderWidth = 2
            ring.layer.borderColor = (secondary ? UIColor.systemOrange : UIColor.white).withAlphaComponent(0.9).cgColor
            ring.backgroundColor = (secondary ? UIColor.systemOrange : UIColor.systemBlue).withAlphaComponent(0.22)
            ring.isUserInteractionEnabled = false
            addSubview(ring)
            UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                ring.transform = CGAffineTransform(scaleX: 1.85, y: 1.85)
                ring.alpha = 0
            } completion: { _ in
                ring.removeFromSuperview()
            }
        }
    }

    @MainActor final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        var parent: PhoneDesktopCanvas
        let picture = RemoteImageView()
        private weak var scrollView: UIScrollView?
        private var attachedTrack: RTCVideoTrack?
        private var dragGesture: UIPanGestureRecognizer?
        private var scrollGesture: UIPanGestureRecognizer?
        private var secondaryGesture: UITapGestureRecognizer?
        private var longPressGesture: UILongPressGestureRecognizer?
        private var dragStarted = false
        private var trackpadLongPressDragging = false
        private var trackpadLastTranslation = CGPoint.zero
        private var trackpadLastLongPressPoint = CGPoint.zero
        private var scrollTranslation = CGPoint.zero
        private var viewportSize = CGSize.zero
        private var sourceSize = CGSize.zero
        private var keyboardOverlap: CGFloat = 0
        private var cursorNormalized = CGPoint(x: 0.5, y: 0.5)
        private var lastTapPointInPicture: CGPoint?
        private var keyboardObservers: [NSObjectProtocol] = []
        private let lightHaptic = UIImpactFeedbackGenerator(style: .light)
        private let mediumHaptic = UIImpactFeedbackGenerator(style: .medium)

        init(_ parent: PhoneDesktopCanvas) {
            self.parent = parent
            super.init()
            startObservingKeyboard()
        }

        func attachTrack(_ track: RTCVideoTrack) {
            guard attachedTrack !== track else { return }
            detachTrack()
            attachedTrack = track
            track.add(picture.video)
        }

        func detachTrack() {
            attachedTrack?.remove(picture.video)
            attachedTrack = nil
        }

        func attach(to view: UIScrollView) {
            scrollView = view
            let drag = UIPanGestureRecognizer(target: self, action: #selector(drag(_:)))
            drag.maximumNumberOfTouches = 1
            let scroll = UIPanGestureRecognizer(target: self, action: #selector(scroll(_:)))
            scroll.minimumNumberOfTouches = 2
            scroll.maximumNumberOfTouches = 2
            let secondary = UITapGestureRecognizer(target: self, action: #selector(secondaryTap(_:)))
            secondary.numberOfTouchesRequired = 2
            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(longPress(_:)))
            longPress.minimumPressDuration = 0.45
            longPress.allowableMovement = 12

            dragGesture = drag
            scrollGesture = scroll
            secondaryGesture = secondary
            longPressGesture = longPress
            for gesture in [drag, scroll, secondary, longPress] {
                gesture.delegate = self
                picture.addGestureRecognizer(gesture)
            }
            updateGestureEnablement(in: view)
            updateCursorVisibility()
        }

        private func startObservingKeyboard() {
            let center = NotificationCenter.default
            let willChange = center.addObserver(
                forName: UIResponder.keyboardWillChangeFrameNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let userInfo = notification.userInfo
                let endFrame = userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect ?? .zero
                let duration = userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
                Task { @MainActor [weak self] in
                    self?.handleKeyboardFrame(endFrame, duration: duration)
                }
            }
            let willHide = center.addObserver(
                forName: UIResponder.keyboardWillHideNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let duration = notification.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
                Task { @MainActor [weak self] in
                    self?.handleKeyboardFrame(.zero, duration: duration)
                }
            }
            keyboardObservers = [willChange, willHide]
        }

        func stopObservingKeyboard() {
            let center = NotificationCenter.default
            for observer in keyboardObservers { center.removeObserver(observer) }
            keyboardObservers.removeAll()
        }

        private func handleKeyboardFrame(_ screenFrame: CGRect, duration: Double) {
            guard let view = scrollView, let window = view.window else { return }
            let overlap: CGFloat
            if screenFrame.isEmpty || screenFrame.height <= 0 {
                overlap = 0
            } else {
                let frameInWindow = window.convert(screenFrame, from: nil)
                let frameInScroll = view.convert(frameInWindow, from: window)
                overlap = max(0, view.bounds.maxY - frameInScroll.minY)
            }
            guard abs(overlap - keyboardOverlap) > 0.5 else { return }
            let previousOverlap = keyboardOverlap
            keyboardOverlap = overlap
            updateGestureEnablement(in: view)
            UIView.animate(withDuration: max(0.15, duration), delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
                self.center(in: view)
                if overlap > 0, previousOverlap <= 0 {
                    self.ensureFocusedPointVisibleAboveKeyboard(in: view)
                } else if overlap == 0 {
                    self.clampContentOffset(in: view)
                }
            }
        }

        private func ensureFocusedPointVisibleAboveKeyboard(in view: UIScrollView) {
            guard keyboardOverlap > 0, picture.bounds.width > 0, picture.bounds.height > 0 else { return }
            let focusInPicture: CGPoint
            if parent.inputMode == .trackpad {
                focusInPicture = CGPoint(
                    x: cursorNormalized.x * picture.bounds.width,
                    y: cursorNormalized.y * picture.bounds.height
                )
            } else if let tapped = lastTapPointInPicture {
                focusInPicture = tapped
            } else {
                return
            }
            let focusInScroll = CGPoint(
                x: focusInPicture.x * view.zoomScale,
                y: focusInPicture.y * view.zoomScale
            )
            let visibleBottom = view.contentOffset.y + view.bounds.height - keyboardOverlap - 24
            let visibleTop = view.contentOffset.y + 16
            var targetY = view.contentOffset.y
            if focusInScroll.y > visibleBottom {
                targetY += (focusInScroll.y - visibleBottom)
            } else if focusInScroll.y < visibleTop {
                targetY -= (visibleTop - focusInScroll.y)
            }
            let minY = -view.contentInset.top
            let maxY = max(minY, view.contentSize.height - view.bounds.height + view.contentInset.bottom)
            view.contentOffset.y = max(minY, min(maxY, targetY))
        }

        private func clampContentOffset(in view: UIScrollView) {
            let minX = -view.contentInset.left
            let maxX = max(minX, view.contentSize.width - view.bounds.width + view.contentInset.right)
            let minY = -view.contentInset.top
            let maxY = max(minY, view.contentSize.height - view.bounds.height + view.contentInset.bottom)
            view.contentOffset = CGPoint(
                x: max(minX, min(maxX, view.contentOffset.x)),
                y: max(minY, min(maxY, view.contentOffset.y))
            )
        }

        func updateGestureEnablement(in view: UIScrollView) {
            let zoomed = view.zoomScale > 1.02
            let keyboardOpen = keyboardOverlap > 1
            // Never trap the user when zoomed in or typing with keyboard open:
            // in direct mode, 1-finger pan scrolls the viewport naturally while tap clicks and long-press right-clicks.
            view.panGestureRecognizer.isEnabled = !parent.controlling
                || (parent.inputMode == .direct && (zoomed || keyboardOpen))
            longPressGesture?.minimumPressDuration = parent.inputMode == .trackpad ? 0.35 : 0.45
        }

        func updateCursorVisibility() {
            let showCursor = parent.controlling && parent.inputMode == .trackpad
            picture.cursorIndicator.isHidden = !showCursor
            if showCursor {
                positionCursorIndicator()
            }
        }

        private func positionCursorIndicator() {
            guard picture.bounds.width > 0, picture.bounds.height > 0 else { return }
            let pt = CGPoint(
                x: cursorNormalized.x * picture.bounds.width,
                y: cursorNormalized.y * picture.bounds.height
            )
            picture.cursorIndicator.center = pt
            let invScale = 1.0 / max(1.0, scrollView?.zoomScale ?? 1.0)
            picture.cursorIndicator.transform = CGAffineTransform(scaleX: invScale, y: invScale)
        }

        func resetZoom(in view: UIScrollView) {
            view.setZoomScale(1, animated: true)
            center(in: view)
            updateGestureEnablement(in: view)
            parent.onZoomChange?(1)
        }

        func layout(in view: UIScrollView) {
            guard view.bounds.width > 0, view.bounds.height > 0, parent.size.width > 0,
                  (viewportSize != view.bounds.size || sourceSize != parent.size) else { return }
            let previousZoom = view.zoomScale
            let previousCenterNormalized: CGPoint? = if previousZoom > 1, view.contentSize.width > 0, view.contentSize.height > 0 {
                CGPoint(
                    x: max(0, min(1, (view.contentOffset.x + view.contentInset.left + view.bounds.width / 2) / view.contentSize.width)),
                    y: max(0, min(1, (view.contentOffset.y + view.contentInset.top + view.bounds.height / 2) / view.contentSize.height))
                )
            } else { nil }
            viewportSize = view.bounds.size
            sourceSize = parent.size
            view.setZoomScale(1, animated: false)
            let scale = min(view.bounds.width / parent.size.width, view.bounds.height / parent.size.height)
            picture.frame = CGRect(origin: .zero, size: CGSize(width: parent.size.width * scale, height: parent.size.height * scale))
            view.contentSize = picture.bounds.size
            center(in: view)
            if previousZoom > 1 {
                view.setZoomScale(previousZoom, animated: false)
                center(in: view)
                if let centerNorm = previousCenterNormalized {
                    let minX = -view.contentInset.left
                    let maxX = max(minX, view.contentSize.width - view.bounds.width + view.contentInset.right)
                    let minY = -view.contentInset.top
                    let maxY = max(minY, view.contentSize.height - view.bounds.height + view.contentInset.bottom)
                    view.contentOffset = CGPoint(
                        x: max(minX, min(maxX, centerNorm.x * view.contentSize.width - view.bounds.width / 2)),
                        y: max(minY, min(maxY, centerNorm.y * view.contentSize.height - view.bounds.height / 2))
                    )
                }
            }
            positionCursorIndicator()
            updateGestureEnablement(in: view)
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            center(in: scrollView)
            positionCursorIndicator()
            updateGestureEnablement(in: scrollView)
            parent.onZoomChange?(scrollView.zoomScale)
        }

        func center(in view: UIScrollView) {
            let verticalPad = max(0, (view.bounds.height - view.contentSize.height) / 2)
            let horizontalPad = max(0, (view.bounds.width - view.contentSize.width) / 2)
            view.contentInset = UIEdgeInsets(
                top: verticalPad,
                left: horizontalPad,
                bottom: max(verticalPad, keyboardOverlap),
                right: horizontalPad
            )
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard parent.controlling else { return false }
            if gestureRecognizer === dragGesture, parent.inputMode == .direct, let view = scrollView {
                // When zoomed in or keyboard open, defer 1-finger drag to UIScrollView viewport panning.
                if view.zoomScale > 1.02 || keyboardOverlap > 1 {
                    return false
                }
            }
            return true
        }

        func normalized(_ point: CGPoint) -> CGPoint {
            CGPoint(
                x: max(0, min(1, point.x / max(1, picture.bounds.width))),
                y: max(0, min(1, point.y / max(1, picture.bounds.height)))
            )
        }

        private func picturePoint(for normalizedPoint: CGPoint) -> CGPoint {
            CGPoint(
                x: normalizedPoint.x * picture.bounds.width,
                y: normalizedPoint.y * picture.bounds.height
            )
        }

        func emit(_ kind: String, at point: CGPoint) {
            let norm = normalized(point)
            cursorNormalized = norm
            parent.send(.init(kind: kind, x: norm.x, y: norm.y))
        }

        private func emitNormalized(_ kind: String, at norm: CGPoint) {
            parent.send(.init(kind: kind, x: norm.x, y: norm.y))
        }

        func tap(at point: CGPoint, count: Int) {
            guard parent.controlling else {
                parent.onTappedWhileNotControlling?()
                return
            }
            let targetNorm: CGPoint
            let ripplePoint: CGPoint
            if parent.inputMode == .trackpad {
                targetNorm = cursorNormalized
                ripplePoint = picturePoint(for: cursorNormalized)
            } else {
                targetNorm = normalized(point)
                cursorNormalized = targetNorm
                ripplePoint = point
                lastTapPointInPicture = point
            }
            var event = DesktopInput(kind: count == 2 ? "double_click" : "click", x: targetNorm.x, y: targetNorm.y)
            event.click_count = count == 2 ? 2 : 1
            parent.send(event)
            lightHaptic.impactOccurred()
            picture.showTapRipple(at: ripplePoint, secondary: false)
        }

        @objc func secondaryTap(_ gesture: UITapGestureRecognizer) {
            let targetNorm: CGPoint
            let ripplePoint: CGPoint
            if parent.inputMode == .trackpad {
                targetNorm = cursorNormalized
                ripplePoint = picturePoint(for: cursorNormalized)
            } else {
                let loc = gesture.location(in: picture)
                targetNorm = normalized(loc)
                cursorNormalized = targetNorm
                ripplePoint = loc
            }
            emitNormalized("right_click", at: targetNorm)
            mediumHaptic.impactOccurred()
            picture.showTapRipple(at: ripplePoint, secondary: true)
        }

        @objc func longPress(_ gesture: UILongPressGestureRecognizer) {
            if parent.inputMode == .trackpad {
                let locInView = scrollView.map { gesture.location(in: $0) } ?? gesture.location(in: picture)
                switch gesture.state {
                case .began:
                    trackpadLastLongPressPoint = locInView
                    trackpadLongPressDragging = true
                    dragStarted = true
                    mediumHaptic.impactOccurred()
                    picture.showTapRipple(at: picturePoint(for: cursorNormalized), secondary: true)
                    emitNormalized("mouse_down", at: cursorNormalized)
                case .changed:
                    guard trackpadLongPressDragging else { return }
                    let dx = locInView.x - trackpadLastLongPressPoint.x
                    let dy = locInView.y - trackpadLastLongPressPoint.y
                    trackpadLastLongPressPoint = locInView
                    advanceTrackpadCursor(dx: dx, dy: dy)
                case .ended:
                    if trackpadLongPressDragging {
                        emitNormalized("mouse_up", at: cursorNormalized)
                        trackpadLongPressDragging = false
                        dragStarted = false
                    }
                case .cancelled, .failed:
                    cancelDrag()
                default:
                    break
                }
                return
            }

            // Direct mode: long-press triggers intuitive one-handed right-click.
            if gesture.state == .began {
                let point = gesture.location(in: picture)
                lastTapPointInPicture = point
                emit("right_click", at: point)
                mediumHaptic.impactOccurred()
                picture.showTapRipple(at: point, secondary: true)
            }
        }

        @objc func drag(_ gesture: UIPanGestureRecognizer) {
            if parent.inputMode == .trackpad {
                let translation = gesture.translation(in: scrollView ?? picture)
                switch gesture.state {
                case .began:
                    trackpadLastTranslation = translation
                case .changed:
                    let dx = translation.x - trackpadLastTranslation.x
                    let dy = translation.y - trackpadLastTranslation.y
                    trackpadLastTranslation = translation
                    advanceTrackpadCursor(dx: dx, dy: dy)
                case .ended, .cancelled, .failed:
                    trackpadLastTranslation = .zero
                default:
                    break
                }
                return
            }

            let point = gesture.location(in: picture)
            switch gesture.state {
            case .began:
                let movement = gesture.translation(in: picture)
                let start = picture.touchStart ?? CGPoint(x: point.x - movement.x, y: point.y - movement.y)
                lastTapPointInPicture = start
                emit("mouse_down", at: start)
                dragStarted = true
                emit("mouse_move", at: point)
            case .changed:
                if dragStarted { emit("mouse_move", at: point) }
            case .ended:
                if dragStarted {
                    emit("mouse_up", at: point)
                    dragStarted = false
                }
            case .cancelled, .failed:
                cancelDrag()
            default:
                break
            }
        }

        private func advanceTrackpadCursor(dx: CGFloat, dy: CGFloat) {
            guard picture.bounds.width > 0, picture.bounds.height > 0 else { return }
            let speed = hypot(dx, dy)
            // Gentle acceleration curve: surgical precision on slow moves, quick cross-screen travel on flicks.
            let gain: CGFloat = speed < 4 ? 0.9 : min(2.4, 1.0 + (speed - 4) * 0.06)
            let zoomDivisor = max(1.0, (scrollView?.zoomScale ?? 1.0) * 0.85)
            let normDX = (dx * gain) / (picture.bounds.width * zoomDivisor)
            let normDY = (dy * gain) / (picture.bounds.height * zoomDivisor)
            cursorNormalized = CGPoint(
                x: max(0, min(1, cursorNormalized.x + normDX)),
                y: max(0, min(1, cursorNormalized.y + normDY))
            )
            positionCursorIndicator()
            emitNormalized("mouse_move", at: cursorNormalized)
            autoPanViewportToCursor()
        }

        private func autoPanViewportToCursor() {
            guard let view = scrollView, view.zoomScale > 1.02 || keyboardOverlap > 1 else { return }
            let cursorInScroll = CGPoint(
                x: cursorNormalized.x * view.contentSize.width,
                y: cursorNormalized.y * view.contentSize.height
            )
            let margin: CGFloat = 32
            let visibleLeft = view.contentOffset.x + margin
            let visibleRight = view.contentOffset.x + view.bounds.width - margin
            let visibleTop = view.contentOffset.y + margin
            let visibleBottom = view.contentOffset.y + view.bounds.height - keyboardOverlap - margin
            var nextOffset = view.contentOffset
            if cursorInScroll.x < visibleLeft { nextOffset.x -= (visibleLeft - cursorInScroll.x) }
            else if cursorInScroll.x > visibleRight { nextOffset.x += (cursorInScroll.x - visibleRight) }
            if cursorInScroll.y < visibleTop { nextOffset.y -= (visibleTop - cursorInScroll.y) }
            else if cursorInScroll.y > visibleBottom { nextOffset.y += (cursorInScroll.y - visibleBottom) }
            let minX = -view.contentInset.left
            let maxX = max(minX, view.contentSize.width - view.bounds.width + view.contentInset.right)
            let minY = -view.contentInset.top
            let maxY = max(minY, view.contentSize.height - view.bounds.height + view.contentInset.bottom)
            view.contentOffset = CGPoint(
                x: max(minX, min(maxX, nextOffset.x)),
                y: max(minY, min(maxY, nextOffset.y))
            )
        }

        @objc func scroll(_ gesture: UIPanGestureRecognizer) { handleScroll(gesture) }

        func handleScroll(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .began { scrollTranslation = .zero }
            guard gesture.state == .began || gesture.state == .changed else { return }
            let next = gesture.translation(in: picture)
            let targetNorm = parent.inputMode == .trackpad ? cursorNormalized : normalized(gesture.location(in: picture))
            let scale = parent.size.width / max(1, picture.bounds.width)
            let dx = Int(max(-1000, min(1000, (next.x - scrollTranslation.x) * scale)))
            let dy = Int(max(-1000, min(1000, (next.y - scrollTranslation.y) * scale)))
            if dx != 0 || dy != 0 {
                parent.send(.init(kind: "scroll", x: targetNorm.x, y: targetNorm.y, delta: dy, delta_x: dx))
                scrollTranslation = next
            }
        }

        func cancelDrag() {
            trackpadLongPressDragging = false
            if dragStarted {
                parent.send(.init(kind: "reset"))
                dragStarted = false
            }
        }
    }
}

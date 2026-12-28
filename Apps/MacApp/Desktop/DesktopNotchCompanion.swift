import AppKit
import Observation
import QuartzCore
import SwiftUI
import MoMoAgentClient

@MainActor @Observable
final class DesktopNotchPresentation {
    var expanded = false
    var contentMounted = false
    var headerHovered = false
    var cardHeight: CGFloat = 180
}

/// A nonactivating panel attaches to the camera housing instead of consuming a menu-bar slot.
@MainActor
final class DesktopNotchCompanion: NSObject {
    let presentation = DesktopNotchPresentation()
    private weak var model: DesktopModel?
    private var undo: DesktopCompanionDismissUndo?
    private var panel: DesktopNotchPanel?
    private var host: NSHostingView<DesktopNotchView>?
    private var layout: DesktopNotchLayout?
    private var isTargetExpanded = false
    private var panelCanvasContentHeight: CGFloat = 0
    private var transitionGeneration: UInt64 = 0
    private var settleTask: Task<Void, Never>?
    private var headerTrackingArea: NSTrackingArea?
    private var localMonitor: Any?
    private var globalMonitor: Any?

    func install(
        model: DesktopModel,
        layout: DesktopNotchLayout,
        undo: DesktopCompanionDismissUndo,
        openChat: @escaping () -> Void,
        openToday: @escaping () -> Void,
        dispatchTodo: @escaping (TodayTodoItem) -> Void
    ) {
        guard panel == nil else { return }
        self.model = model
        self.undo = undo
        self.layout = layout
        let panel = DesktopNotchPanel(contentRect: layout.compactFrame)
        let view = DesktopNotchView(
            model: model,
            presentation: presentation,
            undo: undo,
            layout: layout,
            toggle: { [weak self] in self?.toggle() },
            heightChanged: { [weak self] in self?.resizeContent($0) },
            openChat: { [weak self] in self?.collapse(); openChat() },
            openToday: { [weak self] in self?.collapse(); openToday() },
            dispatchTodo: { [weak self] item in self?.collapse(); dispatchTodo(item) }
        )
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        let tracking = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        host.addTrackingArea(tracking)
        panel.contentView = host
        self.panel = panel
        self.host = host
        self.headerTrackingArea = tracking
        panel.onEscape = { [weak self] in self?.collapse() }
        panel.onUndo = { [weak undo] in undo?.undo() ?? false }
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(spaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
        panel.orderFrontRegardless()
    }

    @objc private func spaceChanged() {
        collapse(immediate: true)
        panel?.orderFrontRegardless()
    }

    private func toggle() {
        if isTargetExpanded {
            collapse()
        } else {
            expand()
        }
    }

    func show() { expand() }

    private func expand() {
        guard !isTargetExpanded, let layout, let panel else { return }
        isTargetExpanded = true
        settleTask?.cancel()
        settleTask = nil
        transitionGeneration &+= 1
        let generation = transitionGeneration
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        model?.refreshCompanionData()

        let alreadyMounted = presentation.contentMounted
        if !alreadyMounted {
            presentation.contentMounted = true
        }

        let targetHeight = max(presentation.cardHeight, 120)
        if !alreadyMounted || targetHeight > panelCanvasContentHeight {
            panelCanvasContentHeight = targetHeight
            applyPanelFrame(layout.expandedCanvasFrame(contentHeight: targetHeight))
        }
        host?.layoutSubtreeIfNeeded()

        panel.orderFrontRegardless()
        panel.makeKey()
        installDismissMonitors()

        if reduced {
            presentation.expanded = true
        } else if alreadyMounted {
            withAnimation(DesktopNotchMotion.expandSpring) {
                presentation.expanded = true
            }
        } else {
            // Commit one display pass at compact geometry inside the transparent canvas
            // so Core Animation interpolates smoothly from the physical notch without jumping.
            panel.displayIfNeeded()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.transitionGeneration == generation, self.isTargetExpanded else { return }
                withAnimation(DesktopNotchMotion.expandSpring) {
                    self.presentation.expanded = true
                }
            }
        }
    }

    private func resizeContent(_ height: CGFloat) {
        guard height > 0, abs(height - presentation.cardHeight) > 0.5 else { return }
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if presentation.expanded && !reduced {
            withAnimation(DesktopNotchMotion.resizeSpring) {
                presentation.cardHeight = height
            }
        } else {
            presentation.cardHeight = height
        }

        guard presentation.contentMounted, let layout else { return }
        if height > panelCanvasContentHeight {
            settleTask?.cancel()
            settleTask = nil
            panelCanvasContentHeight = height
            applyPanelFrame(layout.expandedCanvasFrame(contentHeight: height))
        } else if isTargetExpanded && height < panelCanvasContentHeight {
            let generation = transitionGeneration
            settleTask?.cancel()
            settleTask = Task { [weak self] in
                if !reduced {
                    do { try await Task.sleep(for: DesktopNotchMotion.shrinkCanvasSettleDuration) } catch { return }
                }
                guard let self, self.transitionGeneration == generation,
                      self.isTargetExpanded, let layout = self.layout else { return }
                self.panelCanvasContentHeight = self.presentation.cardHeight
                self.applyPanelFrame(layout.expandedCanvasFrame(contentHeight: self.presentation.cardHeight))
            }
        }
    }

    private func collapse(immediate: Bool = false) {
        guard isTargetExpanded || presentation.expanded || presentation.contentMounted else { return }
        isTargetExpanded = false
        settleTask?.cancel()
        settleTask = nil
        transitionGeneration &+= 1
        let generation = transitionGeneration
        removeDismissMonitors()

        if let model {
            undo?.commitNow(using: model.interestReading)
        }

        let skipAnimation = immediate || !presentation.expanded || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if skipAnimation {
            finishCollapse(resetHover: immediate)
            return
        }

        withAnimation(DesktopNotchMotion.collapseSpring) {
            presentation.expanded = false
        }
        settleTask = Task { [weak self] in
            do { try await Task.sleep(for: DesktopNotchMotion.collapseSettleDuration) } catch { return }
            guard let self, self.transitionGeneration == generation, !self.isTargetExpanded else { return }
            self.finishCollapse(resetHover: false)
        }
    }

    private func finishCollapse(resetHover: Bool) {
        presentation.expanded = false
        presentation.contentMounted = false
        panelCanvasContentHeight = 0
        if let layout { applyPanelFrame(layout.compactFrame) }
        if resetHover {
            presentation.headerHovered = false
        } else {
            syncHeaderHoverWithMouseLocation()
        }
    }

    private func syncHeaderHoverWithMouseLocation() {
        guard let layout else {
            setHeaderHovered(false)
            return
        }
        setHeaderHovered(layout.compactFrame.contains(NSEvent.mouseLocation))
    }

    private func setHeaderHovered(_ hovering: Bool) {
        guard hovering != presentation.headerHovered else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            presentation.headerHovered = hovering
        } else {
            withAnimation(DesktopNotchMotion.hoverSpring) {
                presentation.headerHovered = hovering
            }
        }
    }

    private func updateHeaderHover(forWindowPoint point: NSPoint) {
        guard let panel, let layout else {
            setHeaderHovered(false)
            return
        }
        let visible = layout.visibleFrame(
            inPanelFrame: panel.frame,
            expanded: presentation.expanded,
            contentHeight: presentation.cardHeight
        )
        let headerRect = CGRect(
            x: visible.minX,
            y: visible.maxY - layout.topPadding,
            width: visible.width,
            height: layout.topPadding
        )
        setHeaderHovered(headerRect.contains(point))
    }

    @objc func mouseEntered(with event: NSEvent) {
        updateHeaderHover(forWindowPoint: event.locationInWindow)
    }

    @objc func mouseMoved(with event: NSEvent) {
        updateHeaderHover(forWindowPoint: event.locationInWindow)
    }

    @objc func mouseExited(with event: NSEvent) {
        setHeaderHovered(false)
    }

    private func installDismissMonitors() {
        removeDismissMonitors()
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.collapse() }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self else { return event }
            if event.window !== self.panel {
                self.collapse()
                return event
            }
            if !self.isPointInsideVisibleSurface(event.locationInWindow) {
                self.collapse()
                return nil
            }
            return event
        }
    }

    private func removeDismissMonitors() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        localMonitor = nil
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        globalMonitor = nil
    }

    private func isPointInsideVisibleSurface(_ point: NSPoint) -> Bool {
        guard let panel, let layout else { return false }
        return layout.visibleFrame(
            inPanelFrame: panel.frame,
            expanded: true,
            contentHeight: presentation.cardHeight
        ).contains(point)
    }

    private func applyPanelFrame(_ frame: CGRect) {
        guard let panel, panel.frame != frame else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.setFrame(frame, display: true)
        CATransaction.commit()
    }

    func remove() {
        collapse(immediate: true)
        if let headerTrackingArea { host?.removeTrackingArea(headerTrackingArea) }
        headerTrackingArea = nil
        panel?.close()
        panel = nil
        host = nil
        layout = nil
        model = nil
        undo = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }
}

struct DesktopNotchView: View {
    let model: DesktopModel
    let presentation: DesktopNotchPresentation
    let undo: DesktopCompanionDismissUndo
    var layout: DesktopNotchLayout
    let toggle: () -> Void
    let heightChanged: (CGFloat) -> Void
    let openChat: () -> Void
    let openToday: () -> Void
    let dispatchTodo: (TodayTodoItem) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduced
    @AppStorage(ModelQuotaDisplayMode.storageKey) private var quotaDisplayModeRaw = ModelQuotaDisplayMode.used.rawValue

    private var quotaDisplayMode: ModelQuotaDisplayMode {
        ModelQuotaDisplayMode(rawValue: quotaDisplayModeRaw) ?? .used
    }

    private var surfaceHeight: CGFloat {
        guard presentation.expanded else { return layout.topPadding }
        return min(layout.topPadding + presentation.cardHeight, layout.screen.height - 32)
    }

    var body: some View {
        DesktopNotchSurface(
            expanded: presentation.expanded,
            hovered: presentation.headerHovered && !presentation.expanded,
            targetWidth: presentation.expanded ? layout.expandedWidth : layout.compactWidth,
            targetHeight: surfaceHeight,
            horizontalOffset: layout.islandHorizontalOffset(
                expanded: presentation.expanded,
                inExpandedCanvas: presentation.contentMounted
            ),
            showShadow: presentation.contentMounted
        ) {
            topControl
            if presentation.contentMounted {
                DesktopCompanionCard(
                    model: model,
                    undo: undo,
                    openChat: openChat,
                    openToday: openToday,
                    dispatchTodo: dispatchTodo,
                    drawsBackground: false
                )
                .frame(width: layout.expandedWidth)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heightChanged($0) }
                .opacity(presentation.expanded ? 1 : 0)
                .animation(
                    reduced ? nil : (presentation.expanded ? DesktopNotchMotion.contentAppearAnimation : DesktopNotchMotion.contentDisappearAnimation),
                    value: presentation.expanded
                )
                .scaleEffect(presentation.expanded || reduced ? 1 : 0.96, anchor: .top)
                .offset(y: presentation.expanded || reduced ? 0 : -8)
                .allowsHitTesting(presentation.expanded)
                .accessibilityHidden(!presentation.expanded)
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private var topControl: some View {
        let companion = model.companionState(
            pendingDismissID: undo.pendingItem?.id,
            showingRemainingQuota: quotaDisplayMode.showingRemaining
        )
        return Button(action: toggle) {
            EmptyView()
        }
        .buttonStyle(
            DesktopNotchTriggerStyle(
                expanded: presentation.expanded,
                hovered: presentation.headerHovered,
                reduced: reduced,
                notchWidth: layout.notch.width,
                topPadding: layout.topPadding,
                quotaRing: companion.quotaRing,
                online: companion.online
            )
        )
        .accessibilityLabel(presentation.expanded ? String(localized: "收起 MoMo") : String(localized: "MoMo，\(companion.subtitle)"))
        .accessibilityIdentifier("companion.notch")
    }
}

private struct DesktopNotchTriggerStyle: ButtonStyle {
    let expanded: Bool
    let hovered: Bool
    let reduced: Bool
    let notchWidth: CGFloat
    let topPadding: CGFloat
    let quotaRing: DesktopCompanionQuotaRing
    let online: Bool

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        let momoScale: CGFloat = {
            if reduced { return 1.0 }
            if pressed { return 0.94 }
            if !expanded && hovered { return 1.12 }
            if expanded && hovered { return 1.06 }
            return 1.0
        }()
        let ringScale: CGFloat = {
            if reduced { return 1.0 }
            if pressed { return 0.95 }
            if !expanded && hovered { return 1.05 }
            return 1.0
        }()
        let momoOpacity: Double = expanded ? (hovered ? 0.96 : 0.72) : (hovered ? 1.0 : 0.90)

        HStack(spacing: 0) {
            ZStack {
                Circle()
                    .fill(.white.opacity(!expanded && hovered ? 0.12 : 0))
                    .frame(width: 30, height: 30)
                    .blur(radius: 4)
                Image("MoMoStill")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 25, height: 25)
                    .foregroundStyle(.white.opacity(momoOpacity))
                    .scaleEffect(momoScale)
            }
            .frame(width: 44, height: topPadding)
            Color.clear.frame(width: notchWidth)
            DesktopNotchQuotaRing(ring: quotaRing, online: online)
                .scaleEffect(ringScale)
                .frame(width: 44, height: topPadding)
        }
        .frame(maxWidth: .infinity)
        .frame(height: topPadding)
        .contentShape(Rectangle())
        .animation(reduced ? nil : (pressed ? DesktopNotchMotion.pressSpring : DesktopNotchMotion.hoverSpring), value: pressed)
    }
}

struct DesktopCompanionAttachment: View {
    let model: DesktopModel
    let companion: DesktopCompanionController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        CompanionMainWindowReader { companion.mainWindow = $0 }.frame(width: 0, height: 0).onAppear {
            companion.install(
                model: model,
                openChat: {
                    model.selection = "chat"
                    if !companion.focusMainWindow() { openWindow(id: "main") }
                    NSApplication.shared.activate(ignoringOtherApps: true)
                },
                openToday: {
                    model.selection = "today"
                    Task { @MainActor in await model.interestReading.selectLatestDay() }
                    if !companion.focusMainWindow() { openWindow(id: "main") }
                    NSApplication.shared.activate(ignoringOtherApps: true)
                },
                dispatchTodo: { todo in
                    model.dispatchTodoToChat(todo)
                    if !companion.focusMainWindow() { openWindow(id: "main") }
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }
            )
        }
    }
}

private struct CompanionMainWindowReader: NSViewRepresentable {
    let attached: (NSWindow) -> Void
    final class Host: NSView {
        var attached: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { attached?(window) }
        }
    }
    func makeNSView(context: Context) -> Host {
        let view = Host(); view.attached = attached; return view
    }
    func updateNSView(_ view: Host, context: Context) { view.attached = attached }
}

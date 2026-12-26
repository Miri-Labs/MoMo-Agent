import SwiftUI
import MoMoAgentClient

// MARK: - Pure Orbit Graph Geometry & Node Helpers (Shared iOS + macOS)

enum MemoryOrbitGeometry {
    static let verticalNodeMargin: CGFloat = 34

    static func ellipseRadii(for size: CGSize) -> (rx: CGFloat, ry: CGFloat, edgeMargin: CGFloat) {
        let w = size.width
        let h = size.height
        let verticalCap = max(44, h * 0.48 - verticalNodeMargin)
        if w <= 460 {
            let rx = min(116, max(78, w * 0.31))
            let ry = min(verticalCap, min(142, max(92, h * 0.355)))
            return (rx, ry, 16)
        }
        let rx = min(240, max(116, w * 0.31))
        let ry = min(verticalCap, min(185, max(96, h * 0.34)))
        return (rx, ry, 24)
    }

    static func orbitPoint(
        angle: Double,
        center: CGPoint,
        radii: (rx: CGFloat, ry: CGFloat, edgeMargin: CGFloat),
        canvasSize: CGSize,
        node: MemoryGraphNode
    ) -> CGPoint {
        let rawX = center.x + cos(angle) * radii.rx
        let rawY = center.y + sin(angle) * radii.ry
        let halfW = estimatedOrbitHalfWidth(for: node)
        let minX = radii.edgeMargin + halfW
        let maxX = max(minX, canvasSize.width - radii.edgeMargin - halfW)
        let minY = verticalNodeMargin
        let maxY = max(minY, canvasSize.height - verticalNodeMargin)
        return CGPoint(
            x: min(max(rawX, minX), maxX),
            y: min(max(rawY, minY), maxY)
        )
    }

    static func estimatedOrbitHalfWidth(for node: MemoryGraphNode) -> CGFloat {
        if node.isPerson {
            return 32
        }
        let units = node.label.unicodeScalars.reduce(CGFloat(0)) { acc, scalar in
            acc + (scalar.value > 127 ? 12.4 : 7.0)
        }
        let iconAllowance: CGFloat = 18
        let estimated = min(148, units + iconAllowance + 24)
        return estimated * 0.5
    }

    static func orbitAngles(count: Int) -> [Double] {
        switch count {
        case 0: return []
        case 1: return [-.pi / 2]
        case 2: return [-.pi * 0.72, -.pi * 0.28]
        case 3: return [-.pi / 2, .pi * 0.18, .pi * 0.82]
        case 4: return [-.pi * 0.75, -.pi * 0.25, .pi * 0.25, .pi * 0.75]
        case 5: return [-.pi / 2, -.pi * 0.19, .pi * 0.28, .pi * 0.72, -.pi * 0.81]
        default: return [-.pi / 2, -.pi * 0.19, .pi * 0.19, .pi / 2, .pi * 0.81, -.pi * 0.81]
        }
    }

    static func resolveMemoryID(for node: MemoryGraphNode, in memories: [ContextMemory]) -> String? {
        if memories.contains(where: { $0.id == node.memoryId }) {
            return node.memoryId
        }
        let targetPath = node.id.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        if let matched = memories.first(where: {
            ($0.path?.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()) == targetPath
        }) {
            return matched.id
        }
        return node.memoryId.isEmpty ? nil : node.memoryId
    }

    static func threadSymbolName(for node: MemoryGraphNode) -> String {
        if node.isLife { return "heart.fill" }
        if node.isProject { return "folder.fill" }
        if node.isTopic { return "book.closed.fill" }
        return "doc.text.fill"
    }
}

// MARK: - Orbit Palette & Styles

struct OrbitPastelTone {
    let bg: Color
    let fg: Color

    static func resolve(_ key: String, dark: Bool) -> OrbitPastelTone {
        switch key {
        case "lavender":
            return dark
                ? OrbitPastelTone(bg: .orbitHex(0x2B2440), fg: .orbitHex(0xBAA9FF))
                : OrbitPastelTone(bg: .orbitHex(0xEAE3FF), fg: .orbitHex(0x6D54CF))
        case "mint":
            return dark
                ? OrbitPastelTone(bg: .orbitHex(0x1D3327), fg: .orbitHex(0x7EE0A6))
                : OrbitPastelTone(bg: .orbitHex(0xDCF4E5), fg: .orbitHex(0x2C8E56))
        case "peach":
            return dark
                ? OrbitPastelTone(bg: .orbitHex(0x38251D), fg: .orbitHex(0xFFB28C))
                : OrbitPastelTone(bg: .orbitHex(0xFDE9DC), fg: .orbitHex(0xC7693B))
        case "butter":
            return dark
                ? OrbitPastelTone(bg: .orbitHex(0x342D1B), fg: .orbitHex(0xF2D07A))
                : OrbitPastelTone(bg: .orbitHex(0xFCF1D4), fg: .orbitHex(0xA87C22))
        case "rose":
            return dark
                ? OrbitPastelTone(bg: .orbitHex(0x38212A), fg: .orbitHex(0xFFA0BC))
                : OrbitPastelTone(bg: .orbitHex(0xFDE4EC), fg: .orbitHex(0xC75073))
        case "mist":
            return dark
                ? OrbitPastelTone(bg: .orbitHex(0x24262B), fg: .orbitHex(0x8E929B))
                : OrbitPastelTone(bg: .orbitHex(0xECEEEB), fg: .orbitHex(0x8B8E93))
        default: // sky
            return dark
                ? OrbitPastelTone(bg: .orbitHex(0x222B42), fg: .orbitHex(0x97B8FF))
                : OrbitPastelTone(bg: .orbitHex(0xE3ECFF), fg: .orbitHex(0x4472DF))
        }
    }
}

struct OrbitGraphPalette {
    let dark: Bool
    var bg: Color { dark ? .orbitHex(0x0E0F12) : .orbitHex(0xF6F7F5) }
    var surface: Color { dark ? .orbitHex(0x1A1B1F) : .white }
    var surfaceBorder: Color { dark ? Color.white.opacity(0.08) : Color.black.opacity(0.045) }
    var fill: Color { dark ? Color.white.opacity(0.085) : Color(red: 118/255, green: 124/255, blue: 120/255).opacity(0.09) }
    var label: Color { dark ? .orbitHex(0xF4F5F7) : .orbitHex(0x1E1F22) }
    var label2: Color { dark ? .orbitHex(0x92959D) : .orbitHex(0x6E7075) }
    var label3: Color { dark ? .orbitHex(0x63666E) : .orbitHex(0xA3A6AB) }
    var sep: Color { dark ? Color.white.opacity(0.09) : Color.black.opacity(0.08) }
    var tint: Color { dark ? .orbitHex(0x7CA4FF) : .orbitHex(0x5886F4) }
    var tintSoft: Color { tint.opacity(dark ? 0.16 : 0.11) }
    var orbitGuide: Color { dark ? Color.white.opacity(0.055) : Color.black.opacity(0.055) }
    var ray: Color { tint.opacity(dark ? 0.34 : 0.30) }
    var relTxt: Color { dark ? .orbitHex(0x8E93A0) : .orbitHex(0x686C75) }
    var rim: Color { dark ? .orbitHex(0x1A1B1F) : .white }
    var mutedFolder: Color { dark ? .orbitHex(0x8E929B) : .orbitHex(0x9AA0AA) }
    var segThumb: Color { dark ? Color(red: 96/255, green: 100/255, blue: 110/255).opacity(0.58) : .white }
    var segThumbShadow: Color { Color.black.opacity(dark ? 0.28 : 0.08) }
    var hubShadow: Color { Color.black.opacity(dark ? 0.30 : 0.065) }
    var nodeShadow: Color { Color.black.opacity(dark ? 0.45 : 0.07) }
    var cardShadow: Color { Color.black.opacity(dark ? 0.40 : 0.055) }
    var glassBorder: Color { dark ? Color.white.opacity(0.11) : Color.black.opacity(0.055) }
    var glassShadow: Color { Color.black.opacity(dark ? 0.42 : 0.06) }
}

struct OrbitNodePressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .animation(reduceMotion ? nil : .spring(duration: 0.20, bounce: 0.10), value: configuration.isPressed)
    }
}

private extension View {
    @ViewBuilder
    func orbitGlassCircle(palette: OrbitGraphPalette, reduceTransparency: Bool) -> some View {
        #if os(iOS)
        if !reduceTransparency, #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: .circle)
        } else {
            self
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().stroke(palette.glassBorder, lineWidth: 0.5))
                .shadow(color: palette.glassShadow, radius: 10, x: 0, y: 3)
        }
        #else
        self
            .background(palette.surface, in: Circle())
            .overlay(Circle().stroke(palette.glassBorder, lineWidth: 0.6))
            .shadow(color: palette.glassShadow, radius: 6, x: 0, y: 1.5)
        #endif
    }

    @ViewBuilder
    func orbitGlassCapsule(palette: OrbitGraphPalette, reduceTransparency: Bool) -> some View {
        #if os(iOS)
        if !reduceTransparency, #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: .capsule)
        } else {
            self
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(palette.glassBorder, lineWidth: 0.5))
                .shadow(color: palette.glassShadow, radius: 10, x: 0, y: 3)
        }
        #else
        self
            .background(palette.fill, in: Capsule())
            .overlay(Capsule().stroke(palette.glassBorder, lineWidth: 0.6))
        #endif
    }
}

private extension Color {
    static func orbitHex(_ value: UInt32) -> Color {
        Color(
            red: Double((value >> 16) & 0xFF) / 255.0,
            green: Double((value >> 8) & 0xFF) / 255.0,
            blue: Double(value & 0xFF) / 255.0
        )
    }
}

// MARK: - Shared Orbit Scope & Window Controls

struct MemoryOrbitScopePicker: View {
    @Binding var walk: MemoryGraphWalkState
    let snapshot: MemoryGraphSnapshot?
    let palette: OrbitGraphPalette
    var compact: Bool = false
    @Namespace private var segmentNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        HStack(spacing: 2) {
            ForEach(MemoryGraphScope.allCases, id: \.self) { scope in
                let isSelected = walk.scope == scope
                Button {
                    guard let snapshot else {
                        walk.scope = scope
                        return
                    }
                    withAnimation(reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.08)) {
                        walk.switchScope(scope, in: snapshot)
                    }
                } label: {
                    Text(scope.displayTitle)
                        .font(.system(size: compact ? 12.5 : 13.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? palette.label : palette.label2)
                        .padding(.horizontal, compact ? 13 : 15)
                        .padding(.vertical, compact ? 4.5 : 6.5)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(palette.segThumb)
                                    .shadow(color: palette.segThumbShadow, radius: 4, x: 0, y: 1.5)
                                    .matchedGeometryEffect(id: "orbitScopeThumb", in: segmentNamespace)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("memoryGraph.scope.\(scope.rawValue)")
            }
        }
        .padding(compact ? 2.5 : 3)
        .orbitGlassCapsule(palette: palette, reduceTransparency: reduceTransparency)
    }
}

struct MemoryOrbitWindowMenu: View {
    @Binding var walk: MemoryGraphWalkState
    let snapshot: MemoryGraphSnapshot?
    let palette: OrbitGraphPalette
    var compact: Bool = false
    let onRefresh: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Menu {
            ForEach(MemoryGraphWindow.allCases, id: \.self) { win in
                Button {
                    guard let snapshot else {
                        walk.window = win
                        return
                    }
                    withAnimation(reduceMotion ? nil : .spring(duration: 0.36, bounce: 0.06)) {
                        walk.switchWindow(win, in: snapshot)
                    }
                } label: {
                    if walk.window == win {
                        Label(win.menuLabel, systemImage: "checkmark")
                    } else {
                        Text(win.menuLabel)
                    }
                }
            }
            Divider()
            Button(action: onRefresh) {
                Label("刷新图谱", systemImage: "arrow.clockwise")
            }
        } label: {
            HStack(spacing: 4) {
                Text(walk.window.compactLabel)
                    .font(.system(size: compact ? 12 : 12.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(palette.label)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(palette.label2)
            }
            .padding(.horizontal, compact ? 10 : 12)
            .frame(height: compact ? 28 : 38)
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        #endif
        .orbitGlassCapsule(palette: palette, reduceTransparency: reduceTransparency)
        .accessibilityIdentifier("memoryGraph.windowMenu")
    }
}

// MARK: - Shared Ego-Centric Orbit Graph Surface

/// Cross-platform interactive Ego-Centric Orbit Walk surface powering both
/// iOS `MemoryOrbitGraphView` and macOS `DesktopMemory` graph mode.
struct MemoryOrbitGraphSurface: View {
    let snapshot: MemoryGraphSnapshot?
    let memories: [ContextMemory]
    let isRefreshing: Bool
    let failure: String?
    let unsupported: Bool
    @Binding var walk: MemoryGraphWalkState
    var showsTopBar: Bool = true
    var onBack: (() -> Void)? = nil
    let onRefresh: () -> Void
    let onOpenNote: (String) -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var centerNode: MemoryGraphNode? {
        guard let snapshot, let id = walk.centerID else { return nil }
        return snapshot.nodes[id]
    }

    private var currentOrbit: (entries: [MemoryGraphOrbitEntry], totalCount: Int) {
        guard let snapshot, let id = walk.centerID else { return ([], 0) }
        return snapshot.orbit(for: id, window: walk.window, limit: 6)
    }

    private var activeHubs: [MemoryGraphNode] {
        guard let snapshot else { return [] }
        return snapshot.hubNodes(scope: walk.scope, window: walk.window)
    }

    var body: some View {
        let palette = OrbitGraphPalette(dark: scheme == .dark)

        VStack(spacing: 0) {
            if showsTopBar {
                topNavigationBar(palette: palette)
            }

            if let snapshot, !snapshot.isEmpty, let center = centerNode {
                let orbit = currentOrbit
                let inspectedEntry = walk.inspectedEdgeTargetID.flatMap { targetID in
                    orbit.entries.first { $0.node.id == targetID }
                }

                focusHubStrip(hubs: activeHubs, palette: palette)

                orbitCanvasStage(
                    center: center,
                    orbitEntries: orbit.entries,
                    inspectedTargetID: inspectedEntry?.node.id,
                    palette: palette
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                bottomContextCard(
                    center: center,
                    inspectedEntry: inspectedEntry,
                    totalConnections: orbit.totalCount,
                    snapshot: snapshot,
                    palette: palette
                )
                #if os(macOS)
                .frame(maxWidth: 560)
                #endif
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            } else {
                emptyOrLoadingState(palette: palette)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        #if os(iOS)
        .background(palette.bg.ignoresSafeArea())
        .sensoryFeedback(.selection, trigger: walk.centerID)
        .sensoryFeedback(.selection, trigger: walk.inspectedEdgeTargetID)
        #else
        .background(palette.bg)
        #endif
    }

    // MARK: - Top Control Bar

    private func topNavigationBar(palette: OrbitGraphPalette) -> some View {
        HStack(spacing: 10) {
            if let onBack {
                Button(action: onBack) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(palette.label)
                        .frame(width: 38, height: 38)
                }
                .buttonStyle(.plain)
                .orbitGlassCircle(palette: palette, reduceTransparency: reduceTransparency)
                .accessibilityLabel(String(localized: "返回"))
                .accessibilityIdentifier("memoryGraph.backButton")
            }

            Spacer(minLength: 4)

            MemoryOrbitScopePicker(
                walk: $walk,
                snapshot: snapshot,
                palette: palette
            )

            Spacer(minLength: 4)

            MemoryOrbitWindowMenu(
                walk: $walk,
                snapshot: snapshot,
                palette: palette,
                onRefresh: onRefresh
            )
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    // MARK: - Horizontal Focus Hub Strip

    private func focusHubStrip(hubs: [MemoryGraphNode], palette: OrbitGraphPalette) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(hubs) { hub in
                        let isActive = hub.id == walk.centerID
                        let tone = OrbitPastelTone.resolve(hub.tone, dark: scheme == .dark)

                        Button {
                            guard let snapshot else { return }
                            withAnimation(reduceMotion ? nil : .spring(duration: 0.40, bounce: 0.08)) {
                                walk.selectHub(hub.id, in: snapshot)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                if hub.isPerson, let mono = hub.mono, !mono.isEmpty {
                                    Text(mono)
                                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                        .foregroundStyle(tone.fg)
                                        .frame(width: 17, height: 17)
                                        .background(tone.bg, in: Circle())
                                        .padding(.leading, -3)
                                } else {
                                    Image(systemName: MemoryOrbitGeometry.threadSymbolName(for: hub))
                                        .font(.system(size: 10.5, weight: .medium))
                                        .foregroundStyle(isActive ? palette.tint : palette.label3)
                                }
                                Text(hub.label)
                                    .font(.system(size: 12.5, weight: isActive ? .semibold : .medium, design: .rounded))
                                    .foregroundStyle(isActive ? palette.label : palette.label2)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 12)
                            .frame(height: 31)
                            .background(
                                Capsule()
                                    .fill(isActive ? palette.surface : palette.fill)
                                    .shadow(
                                        color: isActive ? palette.hubShadow : .clear,
                                        radius: isActive ? 8 : 0,
                                        x: 0,
                                        y: isActive ? 2 : 0
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .id(hub.id)
                        .accessibilityIdentifier("memoryGraph.hub.\(hub.id)")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .onChange(of: walk.centerID) { _, newID in
                guard let newID, hubs.contains(where: { $0.id == newID }) else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                    proxy.scrollTo(newID, anchor: .center)
                }
            }
        }
    }

    // MARK: - Symmetric Elliptical 1-Hop Orbit

    private func orbitCanvasStage(
        center: MemoryGraphNode,
        orbitEntries: [MemoryGraphOrbitEntry],
        inspectedTargetID: String?,
        palette: OrbitGraphPalette
    ) -> some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let cx = w * 0.5
            let cy = h * 0.48
            let radii = MemoryOrbitGeometry.ellipseRadii(for: geo.size)
            let rx = radii.rx
            let ry = radii.ry
            let angles = MemoryOrbitGeometry.orbitAngles(count: orbitEntries.count)
            let positions: [(entry: MemoryGraphOrbitEntry, point: CGPoint)] = zip(orbitEntries, angles).map { entry, ang in
                let pt = MemoryOrbitGeometry.orbitPoint(
                    angle: ang,
                    center: CGPoint(x: cx, y: cy),
                    radii: radii,
                    canvasSize: geo.size,
                    node: entry.node
                )
                return (entry, pt)
            }

            ZStack {
                // 1. Quiet ellipse guide ring + delicate dotted radial spokes
                Canvas { context, _ in
                    let ellipseRect = CGRect(x: cx - rx, y: cy - ry, width: rx * 2, height: ry * 2)
                    context.stroke(
                        Path(ellipseIn: ellipseRect),
                        with: .color(palette.orbitGuide),
                        lineWidth: 1
                    )

                    let centerPt = CGPoint(x: cx, y: cy)
                    let spokeStyle = StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [2, 5.5])
                    let activeSpokeStyle = StrokeStyle(lineWidth: 2.0, lineCap: .round)
                    for item in positions {
                        var path = Path()
                        path.move(to: centerPt)
                        path.addLine(to: item.point)
                        let isInspected = inspectedTargetID == item.entry.node.id
                        if isInspected {
                            context.stroke(path, with: .color(palette.tint.opacity(0.85)), style: activeSpokeStyle)
                        } else {
                            let dim: Double = inspectedTargetID == nil ? 1.0 : 0.45
                            context.stroke(path, with: .color(palette.ray.opacity(dim)), style: spokeStyle)
                        }
                    }
                }
                .allowsHitTesting(false)

                // 2. Whisper-quiet interactive midpoint relation micro-captions (tap to inspect evidence)
                ForEach(positions, id: \.entry.id) { item in
                    let goingDown = item.point.y > cy + 10
                    let frac: CGFloat = (goingDown && center.isPerson) ? 0.62 : 0.55
                    let mx = cx + (item.point.x - cx) * frac
                    let my = cy + (item.point.y - cy) * frac
                    let isInspected = inspectedTargetID == item.entry.node.id
                    Button {
                        withAnimation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.06)) {
                            walk.toggleEdgeInspection(item.entry.node.id)
                        }
                    } label: {
                        Text(item.entry.rel)
                            .font(.system(size: 10, weight: isInspected ? .semibold : .medium, design: .rounded))
                            .foregroundStyle(isInspected ? palette.tint : palette.relTxt)
                            .padding(.horizontal, isInspected ? 7 : 5)
                            .padding(.vertical, isInspected ? 2.5 : 1.5)
                            .background {
                                if isInspected {
                                    Capsule()
                                        .fill(palette.bg)
                                        .overlay(Capsule().fill(palette.tintSoft))
                                } else {
                                    Capsule()
                                        .fill(palette.bg.opacity(0.94))
                                }
                            }
                            .overlay(
                                Capsule()
                                    .stroke(isInspected ? palette.tint.opacity(0.45) : .clear, lineWidth: 0.75)
                            )
                            .padding(.horizontal, 5)
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .position(x: mx, y: my)
                    .zIndex(isInspected ? 5 : 4)
                    .accessibilityLabel("\(center.label) 与 \(item.entry.node.label) 的关联：\(item.entry.rel)")
                    .accessibilityHint(String(localized: "轻点查看关联依据"))
                    .accessibilityIdentifier("memoryGraph.edgeCaption.\(item.entry.node.id)")
                }

                // 3. Orbiting interactive neighbor nodes (above edge captions so node taps are never occluded)
                ForEach(positions, id: \.entry.id) { item in
                    Button {
                        guard let snapshot else { return }
                        withAnimation(reduceMotion ? nil : .spring(duration: 0.42, bounce: 0.08)) {
                            walk.walkTo(item.entry.node.id, in: snapshot)
                        }
                    } label: {
                        orbitNodeView(node: item.entry.node, isCenter: false, palette: palette)
                    }
                    .buttonStyle(OrbitNodePressStyle())
                    .position(item.point)
                    .zIndex(6)
                    .transition(.scale(scale: 0.72).combined(with: .opacity))
                    .accessibilityIdentifier("memoryGraph.orbitNode.\(item.entry.node.id)")
                }

                // 4. Center hero node on top
                orbitNodeView(node: center, isCenter: true, palette: palette)
                    .onTapGesture {
                        if inspectedTargetID != nil {
                            withAnimation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.06)) {
                                walk.clearEdgeInspection()
                            }
                        }
                    }
                    .position(x: cx, y: cy)
                    .zIndex(10)
                    .id("center:\(center.id)")
                    .accessibilityIdentifier("memoryGraph.centerNode.\(center.id)")
            }
            .animation(reduceMotion ? nil : .spring(duration: 0.42, bounce: 0.08), value: walk.centerID)
            .animation(reduceMotion ? nil : .spring(duration: 0.36, bounce: 0.06), value: walk.window)
        }
    }

    @ViewBuilder
    private func orbitNodeView(
        node: MemoryGraphNode,
        isCenter: Bool,
        palette: OrbitGraphPalette
    ) -> some View {
        let tone = OrbitPastelTone.resolve(node.tone, dark: scheme == .dark)

        if node.isPerson {
            let diameter: CGFloat = isCenter ? 56 : 40
            VStack(spacing: isCenter ? 6 : 5) {
                ZStack {
                    if isCenter {
                        Circle()
                            .fill(palette.tint)
                            .frame(width: diameter + 8, height: diameter + 8)
                            .shadow(color: palette.nodeShadow, radius: 14, x: 0, y: 5)
                        Circle()
                            .fill(palette.rim)
                            .frame(width: diameter + 3, height: diameter + 3)
                    } else {
                        Circle()
                            .fill(palette.rim)
                            .frame(width: diameter + 6, height: diameter + 6)
                            .shadow(color: palette.nodeShadow, radius: 9, x: 0, y: 2.5)
                    }
                    Circle()
                        .fill(tone.bg)
                        .frame(width: diameter, height: diameter)
                    Text(node.mono ?? String(node.label.prefix(1)))
                        .font(.system(size: isCenter ? 19 : 14, weight: .bold, design: .rounded))
                        .foregroundStyle(tone.fg)
                }
                Text(node.label)
                    .font(.system(size: isCenter ? 13 : 11.5, weight: isCenter ? .semibold : .medium, design: .rounded))
                    .foregroundStyle(isCenter ? palette.label : palette.label2)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(palette.bg.opacity(0.92), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .lineLimit(1)
            }
        } else {
            let symbolName = MemoryOrbitGeometry.threadSymbolName(for: node)
            let iconTint: Color = isCenter
                ? palette.tint
                : Self.threadOrbitIconTint(for: node, dark: scheme == .dark, palette: palette)

            HStack(spacing: isCenter ? 7 : 5) {
                Image(systemName: symbolName)
                    .font(.system(size: isCenter ? 13.5 : 11, weight: .semibold))
                    .foregroundStyle(iconTint)
                Text(node.label)
                    .font(.system(size: isCenter ? 14.5 : 12.2, weight: isCenter ? .semibold : .medium, design: .rounded))
                    .foregroundStyle(isCenter ? palette.label : palette.label2)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, isCenter ? 16 : 12)
            .frame(height: isCenter ? 42 : 31)
            .background(
                Capsule()
                    .fill(palette.surface)
                    .shadow(
                        color: palette.nodeShadow,
                        radius: isCenter ? 16 : 8,
                        x: 0,
                        y: isCenter ? 5 : 2.5
                    )
            )
            .overlay(
                Capsule()
                    .stroke(isCenter ? palette.tint : palette.surfaceBorder, lineWidth: isCenter ? 1.8 : 0.6)
            )
            .frame(maxWidth: isCenter ? 224 : 148)
        }
    }

    // MARK: - Calm Docked Bottom Context Card

    private func bottomContextCard(
        center: MemoryGraphNode,
        inspectedEntry: MemoryGraphOrbitEntry?,
        totalConnections: Int,
        snapshot: MemoryGraphSnapshot,
        palette: OrbitGraphPalette
    ) -> some View {
        Group {
            if let inspectedEntry {
                edgeEvidenceCard(
                    center: center,
                    inspectedEntry: inspectedEntry,
                    snapshot: snapshot,
                    palette: palette
                )
            } else {
                nodeContextCard(
                    center: center,
                    totalConnections: totalConnections,
                    snapshot: snapshot,
                    palette: palette
                )
            }
        }
        .padding(.horizontal, 17)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(palette.surface)
                .shadow(color: palette.cardShadow, radius: 18, x: 0, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(palette.surfaceBorder, lineWidth: 0.5)
        )
    }

    private func edgeEvidenceCard(
        center: MemoryGraphNode,
        inspectedEntry: MemoryGraphOrbitEntry,
        snapshot: MemoryGraphSnapshot,
        palette: OrbitGraphPalette
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(palette.tint)
                    .frame(width: 36, height: 36)
                    .background(palette.tintSoft, in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text("\(center.label) · \(inspectedEntry.node.label)")
                        .font(.system(size: 15.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(palette.label)
                        .lineLimit(1)
                    let metaBits = [inspectedEntry.rel, inspectedEntry.lastDate].compactMap { $0 }.filter { !$0.isEmpty }
                    Text(metaBits.joined(separator: " · "))
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(palette.tint)
                        .lineLimit(1)
                }
            }

            Text(inspectedEntry.evidence?.isEmpty == false
                 ? (inspectedEntry.evidence ?? "")
                 : String(localized: "通过近期记忆与活跃信号建立关联"))
                .font(.system(size: 13.5))
                .foregroundStyle(palette.label2)
                .lineLimit(3)
                .lineSpacing(3)
                .accessibilityIdentifier("memoryGraph.edgeEvidenceText")

            Divider()
                .overlay(palette.sep)

            HStack {
                Button {
                    withAnimation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.06)) {
                        walk.clearEdgeInspection()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text("返回 \(center.label)")
                            .font(.system(size: 13, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(palette.label2)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("memoryGraph.edgeDismissButton")

                Spacer(minLength: 8)

                Button {
                    withAnimation(reduceMotion ? nil : .spring(duration: 0.42, bounce: 0.08)) {
                        walk.walkTo(inspectedEntry.node.id, in: snapshot)
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text("前往 \(inspectedEntry.node.label)")
                            .font(.system(size: 13.5, weight: .medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(palette.tint)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("memoryGraph.edgeWalkTargetButton")
            }
        }
    }

    private func nodeContextCard(
        center: MemoryGraphNode,
        totalConnections: Int,
        snapshot: MemoryGraphSnapshot,
        palette: OrbitGraphPalette
    ) -> some View {
        let tone = OrbitPastelTone.resolve(center.tone, dark: scheme == .dark)
        let prevNode = walk.previousNodeID.flatMap { snapshot.nodes[$0] }
        let headerSubtitle: String = {
            var pieces = [
                String(localized: "更新于 \(center.dateLabel)"),
                String(localized: "\(totalConnections) 条关联"),
            ]
            if let statusLabel = center.statusDisplayLabel {
                pieces.append(statusLabel)
            }
            return pieces.joined(separator: " · ")
        }()

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                if center.isPerson {
                    Text(center.mono ?? String(center.label.prefix(1)))
                        .font(.system(size: 14.5, weight: .bold, design: .rounded))
                        .foregroundStyle(tone.fg)
                        .frame(width: 36, height: 36)
                        .background(tone.bg, in: Circle())
                } else {
                    Image(systemName: MemoryOrbitGeometry.threadSymbolName(for: center))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(palette.tint)
                        .frame(width: 36, height: 36)
                        .background(palette.tintSoft, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(center.fullTitle.isEmpty ? center.label : center.fullTitle)
                        .font(.system(size: 15.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(palette.label)
                        .lineLimit(1)
                    Text(headerSubtitle)
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(palette.label2)
                        .lineLimit(1)
                }
            }

            if !center.activityHint.isEmpty {
                Text(center.activityHint)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(palette.label2)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(palette.fill, in: Capsule())
                    .lineLimit(1)
            }

            if !center.summary.isEmpty {
                Text(center.summary)
                    .font(.system(size: 13.5))
                    .foregroundStyle(palette.label2)
                    .lineLimit(2)
                    .lineSpacing(3)
            }

            Divider()
                .overlay(palette.sep)

            HStack {
                if let prevNode {
                    Button {
                        withAnimation(reduceMotion ? nil : .spring(duration: 0.40, bounce: 0.08)) {
                            _ = walk.stepBack()
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 11, weight: .semibold))
                            Text("回到 \(prevNode.label)")
                                .font(.system(size: 13, weight: .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(palette.label2)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("memoryGraph.stepBackButton")
                } else {
                    Text("点连线看依据，点节点继续探索")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.label3)
                }

                Spacer(minLength: 8)

                if let targetID = MemoryOrbitGeometry.resolveMemoryID(for: center, in: memories) {
                    Button {
                        onOpenNote(targetID)
                    } label: {
                        HStack(spacing: 3) {
                            Text("打开笔记")
                                .font(.system(size: 13.5, weight: .medium))
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(palette.tint)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("memoryGraph.openNoteButton")
                }
            }
        }
    }

    // MARK: - Empty / Loading / Older Mac States

    @ViewBuilder
    private func emptyOrLoadingState(palette: OrbitGraphPalette) -> some View {
        if isRefreshing && snapshot == nil {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在加载图谱…")
                    .font(.system(size: 13.5))
                    .foregroundStyle(palette.label2)
            }
        } else if unsupported {
            ContentUnavailableView {
                Label("Mac 端需要更新", systemImage: "arrow.triangle.2.circlepath")
            } description: {
                Text("请将 Mac 端 MoMo Agent 更新至最新版本后查看记忆图谱。")
            }
        } else if let failure {
            ContentUnavailableView {
                Label("暂时无法读取图谱", systemImage: "wifi.slash")
            } description: {
                Text(failure)
            } actions: {
                Button("重试", action: onRefresh)
                    .buttonStyle(.bordered)
            }
        } else {
            ContentUnavailableView {
                Label("还没有足够的记忆关联", systemImage: "point.3.connected.trianglepath.dotted")
            } description: {
                Text("等 MoMo 沉淀更多主线与人物笔记后，这里会自动浮现你的近期关注脉络。")
            }
        }
    }

    private static func threadOrbitIconTint(
        for node: MemoryGraphNode,
        dark: Bool,
        palette: OrbitGraphPalette
    ) -> Color {
        if node.isLife { return OrbitPastelTone.resolve("rose", dark: dark).fg }
        if node.isTopic { return OrbitPastelTone.resolve("lavender", dark: dark).fg }
        return palette.mutedFolder
    }
}

import SwiftUI

extension View {
    #if os(iOS)
    func phonePageSurface(
        background: Color = MoMoPalette.canvas,
        titleDisplayMode: NavigationBarItem.TitleDisplayMode = .inline
    ) -> some View {
        phoneText(.body)
            .foregroundStyle(MoMoPalette.ink)
            .tint(MoMoPalette.ink)
            .background(background)
            .phoneSoftTopEdge()
            .navigationBarTitleDisplayMode(titleDisplayMode)
    }
    #else
    func phonePageSurface(background: Color = MoMoPalette.canvas) -> some View {
        phoneText(.body)
            .foregroundStyle(MoMoPalette.ink)
            .tint(MoMoPalette.ink)
            .background(background)
            .phoneSoftTopEdge()
    }
    #endif
}

// Keep the top transition consistent across native phone reading and settings pages.
extension View {
    @ViewBuilder func phoneSoftTopEdge() -> some View {
        #if os(iOS)
        if #available(iOS 26, *) {
            scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

extension View {
    @ViewBuilder func phoneScrollHeader<Header: View>(@ViewBuilder _ header: () -> Header) -> some View {
        #if os(iOS)
        if #available(iOS 26, *) {
            safeAreaBar(edge: .top, spacing: 0, content: header)
                .scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            VStack(spacing: 0) { header(); self }
        }
        #else
        VStack(spacing: 0) { header(); self }
        #endif
    }
}

#if os(iOS)
/// Extend drawing under the custom top bar (and optionally beneath the floating Liquid Glass
/// composer + TabBar at the bottom) and report the insets needed for chat content.
/// Tracks only vertical edge deltas (`minY` / `maxY`) via `onGeometryChange` so keyboard
/// open/close height changes never re-evaluate the chat transcript on every animation frame.
struct PhoneHeaderViewport<Content: View>: View {
    private let extendBottomEdge: Bool
    private let content: (CGFloat, CGFloat) -> Content
    @State private var visibleMinY: CGFloat?
    @State private var drawingMinY: CGFloat?
    @State private var visibleMaxY: CGFloat?
    @State private var drawingMaxY: CGFloat?

    // Approximate the current avatar header plus a Dynamic Island safe area until geometry arrives.
    private static var initialInset: CGFloat { 160 }
    // Approximate floating TabBar + resting Liquid Glass composer height until geometry arrives.
    private static var initialBottomInset: CGFloat { 148 }

    init(@ViewBuilder content: @escaping (CGFloat) -> Content) {
        self.extendBottomEdge = false
        self.content = { top, _ in content(top) }
    }

    init(extendBottomEdge: Bool, @ViewBuilder content: @escaping (CGFloat, CGFloat) -> Content) {
        self.extendBottomEdge = extendBottomEdge
        self.content = content
    }

    var body: some View {
        if #available(iOS 26, *) {
            Color.clear
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { value in
                    if visibleMinY.map({ abs($0 - value) > 0.5 }) ?? true { visibleMinY = value }
                }
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { value in
                    if extendBottomEdge, visibleMaxY.map({ abs($0 - value) > 0.5 }) ?? true { visibleMaxY = value }
                }
                .overlay {
                    let measuredInset = visibleMinY.flatMap { visibleMinY in
                        drawingMinY.map { max(0, visibleMinY - $0) }
                    }
                    let measuredBottomInset: CGFloat = if extendBottomEdge {
                        visibleMaxY.flatMap { visibleMaxY in
                            drawingMaxY.map { max(0, $0 - visibleMaxY) }
                        } ?? Self.initialBottomInset
                    } else {
                        0
                    }
                    content(measuredInset ?? Self.initialInset, measuredBottomInset)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        // Measure inside `ignoresSafeArea` so `drawingMinY` / `drawingMaxY` reflect the
                        // expanded edges under the top `safeAreaBar` and bottom floating composer + TabBar.
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { value in
                            if drawingMinY.map({ abs($0 - value) > 0.5 }) ?? true { drawingMinY = value }
                        }
                        .ignoresSafeArea(.container, edges: .top)
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { value in
                            if extendBottomEdge, drawingMaxY.map({ abs($0 - value) > 0.5 }) ?? true { drawingMaxY = value }
                        }
                        .ignoresSafeArea(.container, edges: extendBottomEdge ? .bottom : [])
                }
        } else {
            content(0, 0)
        }
    }
}
#endif

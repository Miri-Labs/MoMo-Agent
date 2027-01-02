import SwiftUI
import MoMoAgentClient
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Profile Navigation Destination

enum MoMoProfileDestination: Hashable {
    case preferences
    case memory
}

@MainActor
private enum MoMoProfileDateFormatter {
    static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM.dd.yy"
        return f
    }()
}

// MARK: - Pure MoMo Personal Home

/// Pure identity home entered by tapping MoMo's centered avatar.
/// Keeps settings, scheduled tasks, and device switches out; surfaces only MoMo's live presence
/// and the two silk-drape identity portals ("性格与偏好" & "记忆").
struct MoMoProfileHomeView<MemoryDestination: View>: View {
    let spaceStore: SpaceStore
    let taskStore: RemoteTaskStore?
    let isOnline: Bool
    let fallbackMemoryCount: Int
    var initialDestination: MoMoProfileDestination? = nil
    let onDismiss: () -> Void
    let onTalkToAdjustPreferences: () -> Void
    @ViewBuilder let memoryDestination: () -> MemoryDestination

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.scenePhase) private var scenePhase

    @State private var navPath: [MoMoProfileDestination]
    @State private var revealed = false
    @State private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var justSavedPreferences = false
    @State private var toastMessage: String?
    @State private var toastTask: Task<Void, Never>?

    init(
        spaceStore: SpaceStore,
        taskStore: RemoteTaskStore?,
        isOnline: Bool,
        fallbackMemoryCount: Int,
        initialDestination: MoMoProfileDestination? = nil,
        onDismiss: @escaping () -> Void,
        onTalkToAdjustPreferences: @escaping () -> Void,
        @ViewBuilder memoryDestination: @escaping () -> MemoryDestination
    ) {
        self.spaceStore = spaceStore
        self.taskStore = taskStore
        self.isOnline = isOnline
        self.fallbackMemoryCount = fallbackMemoryCount
        self.initialDestination = initialDestination
        self.onDismiss = onDismiss
        self.onTalkToAdjustPreferences = onTalkToAdjustPreferences
        self.memoryDestination = memoryDestination
        self._navPath = State(initialValue: initialDestination.map { [$0] } ?? [])
    }

    private var animateAmbient: Bool {
        !reduceMotion && !lowPowerMode && scenePhase == .active && navPath.isEmpty
    }

    private var memoryCount: Int {
        let serverCount = spaceStore.profilePreferences?.memoryCount ?? 0
        return max(serverCount, fallbackMemoryCount)
    }

    private var preferencesStamp: String {
        let dateStr = Self.compactStampDate(spaceStore.profilePreferences?.updatedAt)
        if justSavedPreferences {
            return "\(dateStr) · \(String(localized: "刚刚更新"))"
        }
        return "\(dateStr) · PROACTIVE_PREFERENCES"
    }

    private var memoryStamp: String {
        let dateStr = Self.compactStampDate(nil)
        if memoryCount > 0 {
            return "\(dateStr) · \(String(localized: "\(memoryCount) 篇"))"
        }
        return "\(dateStr) · MEMORY"
    }

    private static func compactStampDate(_ epoch: Double?) -> String {
        let date = epoch.map { Date(timeIntervalSince1970: $0) } ?? Date()
        return MoMoProfileDateFormatter.stamp.string(from: date)
    }

    var body: some View {
        Group {
            #if os(macOS)
            ZStack {
                MoMoPalette.sidebar
                switch navPath.last {
                case nil:
                    profileRootStage
                        .sandInsetStage(cornerRadius: 16, fill: MoMoPalette.pane)
                        .transition(.opacity)
                case .preferences:
                    MoMoPreferencesDocumentView(
                        spaceStore: spaceStore,
                        onBack: { popDestination() },
                        onSaved: {
                            justSavedPreferences = true
                            showToast(String(localized: "已更新性格与偏好"))
                        },
                        onTalkToAdjust: {
                            onDismiss()
                            onTalkToAdjustPreferences()
                        }
                    )
                    .sandInsetStage(cornerRadius: 16, fill: MoMoPalette.pane)
                    .transition(.opacity)
                case .memory:
                    VStack(spacing: 0) {
                        macSecondaryTopBar(
                            title: String(localized: "记忆"),
                            backAccessibilityID: "profile.memory.back",
                            onBack: { popDestination() }
                        )
                        memoryDestination()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #else
            NavigationStack(path: $navPath) {
                profileRootStage
                    .toolbarVisibility(.hidden, for: .navigationBar)
                    .navigationDestination(for: MoMoProfileDestination.self) { dest in
                        switch dest {
                        case .preferences:
                            MoMoPreferencesDocumentView(
                                spaceStore: spaceStore,
                                onBack: nil,
                                onSaved: {
                                    justSavedPreferences = true
                                    showToast(String(localized: "已更新性格与偏好"))
                                },
                                onTalkToAdjust: {
                                    onDismiss()
                                    onTalkToAdjustPreferences()
                                }
                            )
                        case .memory:
                            memoryDestination()
                        }
                    }
            }
            #endif
        }
        .onAppear {
            if reduceMotion {
                revealed = true
            } else {
                withAnimation(.spring(response: 0.44, dampingFraction: 0.84)) {
                    revealed = true
                }
            }
        }
        .task {
            await spaceStore.refreshProfilePreferences(minimumInterval: 20)
            if let md = spaceStore.profilePreferences?.content, !md.isEmpty {
                // Warm MarkdownDocument cache off MainActor so tapping "性格与偏好" opens at 0ms.
                Task.detached(priority: .utility) {
                    _ = MarkdownDocument.cached(md)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).receive(on: RunLoop.main)) { _ in
            lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .onDisappear {
            toastTask?.cancel()
            toastTask = nil
        }
    }

    private func pushDestination(_ destination: MoMoProfileDestination) {
        guard navPath.last != destination else { return }
        navPath.append(destination)
    }

    #if os(macOS)
    private func popDestination() {
        guard !navPath.isEmpty else {
            onDismiss()
            return
        }
        if reduceMotion {
            navPath.removeLast()
        } else {
            withAnimation(.easeOut(duration: 0.18)) {
                navPath.removeLast()
            }
        }
    }

    private func macSecondaryTopBar(
        title: String,
        backAccessibilityID: String,
        onBack: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            MacProfileBackButton(accessibilityID: backAccessibilityID, action: onBack)

            Text(title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(MoMoPalette.ink)

            Spacer()
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 8)
    }
    #endif

    private var profileRootStage: some View {
        ZStack(alignment: .top) {
            #if os(iOS)
            MoMoPalette.canvas
                .ignoresSafeArea()
            #endif

            // Seamless full-bleed ambient glow starting from y = 0 (zero sharp horizontal band).
            RadialGradient(
                colors: [
                    MoMoPalette.ink.opacity(colorScheme == .dark ? 0.088 : 0.056),
                    MoMoPalette.ink.opacity(colorScheme == .dark ? 0.024 : 0.018),
                    .clear
                ],
                center: UnitPoint(x: 0.5, y: 0.24),
                startRadius: 8,
                endRadius: 260
            )
            .frame(maxWidth: .infinity)
            .frame(height: 360)
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false)

            ScrollView {
                VStack(spacing: 0) {
                    ProfileHeroPresenceBlock(
                        taskStore: taskStore,
                        isOnline: isOnline,
                        companionDays: spaceStore.profilePreferences?.companionDays,
                        animateAmbient: animateAmbient,
                        revealed: revealed
                    )
                    .padding(.top, topHeroPadding)
                    .padding(.bottom, 26)

                    VStack(spacing: 14) {
                        MoMoSilkPortalCard(
                            variant: .preferences,
                            title: String(localized: "性格与偏好"),
                            subtitle: String(localized: "相处默契 · 可读可改"),
                            stamp: preferencesStamp,
                            symbolName: "heart.fill",
                            animating: animateAmbient,
                            accessibilityID: "profile.card.preferences"
                        ) {
                            pushDestination(.preferences)
                        }
                        .opacity(revealed ? 1 : 0)
                        .offset(y: revealed ? 0 : 24)
                        .scaleEffect(revealed ? 1 : 0.96)
                        .animation(staggerAnimation(delay: 0.08), value: revealed)

                        MoMoSilkPortalCard(
                            variant: .memory,
                            title: String(localized: "记忆"),
                            subtitle: String(localized: "长期脉络 · 人物与活页"),
                            stamp: memoryStamp,
                            symbolName: "bubble.left.fill",
                            animating: animateAmbient,
                            accessibilityID: "profile.card.memory"
                        ) {
                            pushDestination(.memory)
                        }
                        .opacity(revealed ? 1 : 0)
                        .offset(y: revealed ? 0 : 30)
                        .scaleEffect(revealed ? 1 : 0.95)
                        .animation(staggerAnimation(delay: 0.14), value: revealed)
                    }
                    .frame(maxWidth: 460)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 32)
                }
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)

            // Floating top-left liquid-glass back button
            HStack {
                Button(action: onDismiss) {
                    backButtonLabel
                }
                .buttonStyle(.plain)
                #if os(macOS)
                .keyboardShortcut(.escape, modifiers: [])
                #endif
                .accessibilityLabel("返回对话")
                .accessibilityIdentifier("profile.back")
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, topBarPadding)
            .opacity(revealed ? 1 : 0)
            .scaleEffect(revealed ? 1 : 0.90)
            .animation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.84).delay(0.04), value: revealed)

            if let toastMessage {
                VStack {
                    Spacer()
                    Text(toastMessage)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(MoMoPalette.toastInk)
                        .padding(.horizontal, 15)
                        .padding(.vertical, 9)
                        .background(MoMoPalette.toastSurface, in: Capsule())
                        .shadow(color: .black.opacity(0.22), radius: 12, y: 6)
                        .padding(.bottom, 28)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .allowsHitTesting(false)
            }
        }
    }

    private var topBarPadding: CGFloat {
        #if os(macOS)
        return 14
        #else
        return 10
        #endif
    }

    private var topHeroPadding: CGFloat {
        #if os(macOS)
        return 28
        #else
        return 26
        #endif
    }

    private func staggerAnimation(delay: Double) -> Animation? {
        reduceMotion ? nil : .spring(response: 0.46, dampingFraction: 0.84).delay(delay)
    }

    @ViewBuilder
    private var backButtonLabel: some View {
        let icon = Image(systemName: "chevron.left")
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(MoMoPalette.ink)
            .frame(width: 42, height: 42)
            .contentShape(Circle())
        if reduceTransparency {
            icon
                .background(MoMoPalette.paper, in: Circle())
                .overlay { Circle().strokeBorder(MoMoPalette.line, lineWidth: 0.5) }
        } else {
            #if os(iOS)
            if #available(iOS 26, *) {
                icon.glassEffect(.regular.interactive(), in: .circle)
            } else {
                icon.background(.regularMaterial, in: Circle())
                    .overlay { Circle().strokeBorder(MoMoPalette.line, lineWidth: 0.5) }
            }
            #else
            icon.background(MoMoPalette.surface, in: Circle())
                .overlay { Circle().strokeBorder(MoMoPalette.line, lineWidth: 0.5) }
            #endif
        }
    }

    private func showToast(_ message: String) {
        toastTask?.cancel()
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
            toastMessage = message
        }
        toastTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1900))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeIn(duration: 0.2)) {
                toastMessage = nil
            }
        }
    }
}

// MARK: - Isolated Leaf Hero Presence Block (shields Silk Cards from chat streaming redraws)

private struct ProfileHeroPresenceBlock: View {
    let taskStore: RemoteTaskStore?
    let isOnline: Bool
    let companionDays: Int?
    let animateAmbient: Bool
    let revealed: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pokeToken = 0
    @State private var rippleScale: CGFloat = 0.8
    @State private var rippleOpacity: Double = 0

    private var isBusy: Bool {
        taskStore?.hasActiveTask == true
    }

    private var statusLabel: String {
        let base: String
        if !isOnline {
            base = String(localized: "离线")
        } else if isBusy {
            base = String(localized: "正在思考")
        } else {
            base = String(localized: "在线")
        }
        if let days = companionDays, days > 0 {
            return String(localized: "\(base) · 已陪伴 \(days) 天")
        }
        return base
    }

    private func staggerAnimation(delay: Double) -> Animation? {
        reduceMotion ? nil : .spring(response: 0.46, dampingFraction: 0.84).delay(delay)
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                ProfileOrbitRings(animating: animateAmbient, colorScheme: colorScheme)
                    .scaleEffect(revealed ? 1.0 : 0.70)
                    .opacity(revealed ? 1 : 0)
                    .animation(staggerAnimation(delay: 0.05), value: revealed)

                Circle()
                    .stroke(MoMoPalette.ink.opacity(0.24), lineWidth: 1)
                    .frame(width: 68, height: 68)
                    .scaleEffect(rippleScale)
                    .opacity(rippleOpacity)
                    .allowsHitTesting(false)

                PersonalAgentSlot(
                    size: 112,
                    active: animateAmbient,
                    playful: true,
                    expression: !isOnline ? .concerned : (isBusy ? .working : .present),
                    gesture: pokeToken > 0 ? .playfulGreet : nil,
                    gestureToken: pokeToken,
                    action: {
                        pokeToken += 1
                        if !reduceMotion {
                            var resetTx = Transaction()
                            resetTx.disablesAnimations = true
                            withTransaction(resetTx) {
                                rippleScale = 0.78
                                rippleOpacity = 0.34
                            }
                            withAnimation(.easeOut(duration: 0.54)) {
                                rippleScale = 2.45
                                rippleOpacity = 0
                            }
                        }
                    }
                )
                .scaleEffect(pokeToken % 2 == 1 ? 0.94 : 1.0)
                .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.62), value: pokeToken)
            }
            .frame(width: 164, height: 148)
            .padding(.bottom, 6)

            PhoneBrandWordmark(.momo, size: 21)
                .padding(.bottom, 8)

            HStack(spacing: 6) {
                LivePulseDot(
                    color: isOnline ? MoMoPalette.liveDot : MoMoPalette.muted,
                    animating: isOnline && animateAmbient
                )
                Text(statusLabel)
                    .font(.system(size: 13))
                    .foregroundStyle(MoMoPalette.muted)
            }
            .opacity(revealed ? 1 : 0)
            .offset(y: revealed ? 0 : 10)
            .animation(staggerAnimation(delay: 0.08), value: revealed)
            .accessibilityIdentifier("profile.statusLine")
        }
    }
}

// MARK: - Ambient Hero Rings & Live Pulse Dot

private struct ProfileOrbitRings: View {
    let animating: Bool
    let colorScheme: ColorScheme
    @State private var breathingInner = false
    @State private var breathingOuter = false

    var body: some View {
        let ringColor = MoMoPalette.ink.opacity(colorScheme == .dark ? 0.13 : 0.095)
        let outerColor = MoMoPalette.ink.opacity(colorScheme == .dark ? 0.075 : 0.058)
        let auraCore = MoMoPalette.ink.opacity(colorScheme == .dark ? 0.105 : 0.068)

        ZStack {
            Circle()
                .stroke(outerColor, lineWidth: 0.5)
                .frame(width: 162, height: 162)
                .scaleEffect(breathingOuter ? 1.052 : 0.972)
                .opacity(breathingOuter ? 0.96 : 0.55)

            Circle()
                .fill(RadialGradient(colors: [auraCore, .clear], center: .center, startRadius: 0, endRadius: 66))
                .overlay {
                    Circle().stroke(ringColor, lineWidth: 0.75)
                }
                .frame(width: 126, height: 126)
                .scaleEffect(breathingInner ? 1.048 : 0.965)
                .opacity(breathingInner ? 1.0 : 0.70)
        }
        .allowsHitTesting(false)
        .onChange(of: animating, initial: true) { _, isOn in
            if isOn {
                withAnimation(.easeInOut(duration: 4.8).repeatForever(autoreverses: true)) {
                    breathingInner = true
                }
                withAnimation(.easeInOut(duration: 5.4).delay(0.35).repeatForever(autoreverses: true)) {
                    breathingOuter = true
                }
            } else {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    breathingInner = false
                    breathingOuter = false
                }
            }
        }
    }
}

private struct LivePulseDot: View {
    let color: Color
    let animating: Bool
    @State private var pulsing = false

    var body: some View {
        ZStack {
            if animating {
                Circle()
                    .stroke(color, lineWidth: 1)
                    .frame(width: 13, height: 13)
                    .scaleEffect(pulsing ? 1.62 : 0.58)
                    .opacity(pulsing ? 0 : 0.62)
            }
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
        }
        .frame(width: 13, height: 13)
        .onChange(of: animating, initial: true) { _, isOn in
            if isOn {
                withAnimation(.easeOut(duration: 2.6).repeatForever(autoreverses: false)) {
                    pulsing = true
                }
            } else {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) { pulsing = false }
            }
        }
    }
}

// MARK: - Dual Silk-Flow Portal Card (Zero-Jank Decoupled Shadow + Phase-Preserving Metal Shader)

enum MoMoSilkPortalVariant {
    case preferences // Card 1: Alabaster-Paper Silk (light) / Warm Brushed Platinum (dark)
    case memory      // Card 2: Obsidian Ink & Cool Brushed Silver-Slate Silk

    var shaderIndex: Float {
        self == .preferences ? 0.0 : 1.0
    }
}

struct MoMoSilkPortalCard: View {
    let variant: MoMoSilkPortalVariant
    let title: String
    let subtitle: String
    let stamp: String
    let symbolName: String
    let animating: Bool
    let accessibilityID: String
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var pointerNormalized = CGPoint(x: 0.72, y: 0.72)
    #if os(macOS)
    @State private var cardWidth: CGFloat = 420
    #endif
    @State private var phaseAnchorDate = Date()
    @State private var phaseAccumulated: TimeInterval = 2.4

    private var isLightPreferences: Bool {
        variant == .preferences && colorScheme != .dark
    }

    private var titleColor: Color {
        isLightPreferences ? Color(.sRGB, red: 28/255, green: 28/255, blue: 28/255) : .white
    }

    private var subtitleColor: Color {
        isLightPreferences
            ? Color(.sRGB, red: 28/255, green: 28/255, blue: 28/255, opacity: 0.58)
            : Color.white.opacity(0.68)
    }

    private var stampColor: Color {
        isLightPreferences
            ? Color(.sRGB, red: 28/255, green: 28/255, blue: 28/255, opacity: 0.56)
            : Color.white.opacity(0.74)
    }

    private var glyphColor: Color {
        if isLightPreferences {
            return Color(.sRGB, red: 28/255, green: 28/255, blue: 28/255, opacity: isHovered ? 0.58 : 0.36)
        }
        return Color.white.opacity(isHovered ? 0.80 : 0.56)
    }

    private var fallbackGradient: LinearGradient {
        switch (variant, colorScheme == .dark) {
        case (.preferences, false):
            LinearGradient(
                colors: [
                    Color(.sRGB, red: 0.910, green: 0.898, blue: 0.871),
                    Color(.sRGB, red: 0.831, green: 0.816, blue: 0.780),
                    Color(.sRGB, red: 0.761, green: 0.745, blue: 0.706),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case (.preferences, true):
            LinearGradient(
                colors: [
                    Color(.sRGB, red: 0.294, green: 0.282, blue: 0.263),
                    Color(.sRGB, red: 0.204, green: 0.196, blue: 0.180),
                    Color(.sRGB, red: 0.137, green: 0.133, blue: 0.125),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case (.memory, false):
            LinearGradient(
                colors: [
                    Color(.sRGB, red: 0.153, green: 0.169, blue: 0.200),
                    Color(.sRGB, red: 0.098, green: 0.110, blue: 0.133),
                    Color(.sRGB, red: 0.059, green: 0.063, blue: 0.075),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case (.memory, true):
            LinearGradient(
                colors: [
                    Color(.sRGB, red: 0.141, green: 0.161, blue: 0.204),
                    Color(.sRGB, red: 0.090, green: 0.102, blue: 0.129),
                    Color(.sRGB, red: 0.055, green: 0.063, blue: 0.078),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        Button(action: action) {
            ZStack {
                silkSurface
                sheenOverlay
                cardContent
            }
            .frame(maxWidth: .infinity)
            .frame(height: 158)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(
                    isLightPreferences ? Color.black.opacity(0.095) : Color.white.opacity(0.14),
                    lineWidth: 0.75
                )
                .overlay(alignment: .top) {
                    shape.stroke(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(isLightPreferences ? 0.80 : 0.22),
                                .clear
                            ],
                            startPoint: .top,
                            endPoint: .center
                        ),
                        lineWidth: 1
                    )
                }
            }
            // Static shadow attached to an opaque backing shape so 30fps Metal shader frames
            // never trigger per-frame offscreen shadow rasterization.
            .background {
                shape
                    .fill(staticShadowBaseFill)
                    .shadow(
                        color: cardShadowColor,
                        radius: colorScheme == .dark ? 16 : 12,
                        x: 0,
                        y: 7
                    )
            }
            .scaleEffect(isHovered ? 1.006 : 1.0)
            #if os(macOS)
            .rotation3DEffect(
                .degrees(isHovered && !reduceMotion ? (pointerNormalized.x - 0.5) * 4.0 : 0),
                axis: (x: 0, y: 1, z: 0),
                perspective: 0.65
            )
            .rotation3DEffect(
                .degrees(isHovered && !reduceMotion ? (pointerNormalized.y - 0.5) * 3.4 : 0),
                axis: (x: 1, y: 0, z: 0),
                perspective: 0.65
            )
            #endif
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isHovered)
        }
        .buttonStyle(SilkPortalPressStyle(reduceMotion: reduceMotion, cornerRadius: 26))
        .onChange(of: animating) { wasAnimating, isNowAnimating in
            let now = Date()
            if wasAnimating && !isNowAnimating {
                phaseAccumulated += max(0, now.timeIntervalSince(phaseAnchorDate))
            } else if !wasAnimating && isNowAnimating {
                phaseAnchorDate = now
            }
        }
        #if os(macOS)
        .onGeometryChange(for: CGFloat.self) { proxy in
            max(1, proxy.size.width)
        } action: { width in
            cardWidth = width
        }
        .onContinuousHover { phase in
            switch phase {
            case .active(let loc):
                if !isHovered { isHovered = true }
                pointerNormalized = CGPoint(
                    x: min(1, max(0, loc.x / cardWidth)),
                    y: min(1, max(0, 1 - loc.y / 158))
                )
            case .ended:
                isHovered = false
                pointerNormalized = CGPoint(x: 0.72, y: 0.72)
            }
        }
        #endif
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title)，\(subtitle)")
        .accessibilityIdentifier(accessibilityID)
    }

    private var staticShadowBaseFill: Color {
        switch (variant, colorScheme == .dark) {
        case (.preferences, false): Color(.sRGB, red: 0.85, green: 0.835, blue: 0.805)
        case (.preferences, true): Color(.sRGB, red: 0.18, green: 0.175, blue: 0.165)
        case (.memory, _): Color(.sRGB, red: 0.09, green: 0.10, blue: 0.125)
        }
    }

    private var cardShadowColor: Color {
        if colorScheme == .dark {
            return Color.black.opacity(variant == .memory ? 0.62 : 0.48)
        }
        return variant == .memory
            ? Color(.sRGB, red: 14/255, green: 16/255, blue: 22/255, opacity: 0.28)
            : Color(.sRGB, red: 28/255, green: 26/255, blue: 22/255, opacity: 0.12)
    }

    @ViewBuilder
    private var silkSurface: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !animating)) { timeline in
            let elapsed: Float = animating
                ? Float(phaseAccumulated + max(0, timeline.date.timeIntervalSince(phaseAnchorDate)))
                : Float(phaseAccumulated)
            let darkVal: Float = colorScheme == .dark ? 1.0 : 0.0
            let hoverVal: Float = isHovered ? 1.0 : 0.0
            let ptr = pointerNormalized

            fallbackGradient
                .visualEffect { content, proxy in
                    content.colorEffect(
                        ShaderLibrary.momoSilkPortal(
                            .float2(proxy.size),
                            .float(elapsed),
                            .float2(CGSize(width: ptr.x, height: ptr.y)),
                            .float(hoverVal),
                            .float(darkVal),
                            .float(variant.shaderIndex)
                        )
                    )
                }
        }
        .allowsHitTesting(false)
    }

    private var sheenOverlay: some View {
        ZStack {
            if isLightPreferences {
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.22),
                        .clear,
                        Color(.sRGB, red: 48/255, green: 44/255, blue: 38/255, opacity: 0.08)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            } else {
                LinearGradient(
                    colors: [
                        Color.black.opacity(0.20),
                        .clear,
                        Color.black.opacity(0.14)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
            RadialGradient(
                colors: [
                    Color.white.opacity(isLightPreferences ? 0.34 : 0.16),
                    .clear
                ],
                center: UnitPoint(x: pointerNormalized.x, y: 1 - pointerNormalized.y),
                startRadius: 4,
                endRadius: 210
            )
            .opacity(isHovered ? 1.0 : 0.84)
        }
        .allowsHitTesting(false)
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 21, weight: .semibold))
                    .tracking(-0.3)
                    .foregroundStyle(titleColor)
                    .shadow(
                        color: isLightPreferences ? Color.white.opacity(0.45) : Color.black.opacity(0.20),
                        radius: isLightPreferences ? 4 : 6,
                        y: 1
                    )
                Text(subtitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(subtitleColor)
            }

            Spacer(minLength: 0)

            HStack(alignment: .bottom, spacing: 12) {
                Text(stamp)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .tracking(0.6)
                    .monospacedDigit()
                    .foregroundStyle(stampColor)
                    .lineLimit(1)

                Spacer(minLength: 8)

                Image(systemName: symbolName)
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(glyphColor)
                    .scaleEffect(isHovered ? 1.10 : 1.0)
                    .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.72), value: isHovered)
                    .accessibilityHidden(true)
            }
        }
        .padding(.top, 20)
        .padding(.bottom, 18)
        .padding(.horizontal, 22)
    }
}

/// Pure CoreAnimation tactile press style without mutating parent `@State` bindings.
private struct SilkPortalPressStyle: ButtonStyle {
    let reduceMotion: Bool
    let cornerRadius: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color.white.opacity(configuration.isPressed ? 0.06 : 0))
                    .allowsHitTesting(false)
            }
            .scaleEffect(configuration.isPressed ? 0.972 : 1.0)
            .animation(
                reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.78),
                value: configuration.isPressed
            )
    }
}

// MARK: - Preferences Markdown Document Reader & Editor

struct MoMoPreferencesDocumentView: View {
    let spaceStore: SpaceStore
    var onBack: (() -> Void)? = nil
    let onSaved: () -> Void
    let onTalkToAdjust: () -> Void

    @State private var isEditing = false
    @State private var draft = ""
    @State private var saveError: String?

    private var documentText: String {
        spaceStore.profilePreferences?.content ?? ""
    }

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            macPreferencesHeader
            Divider().overlay(MoMoPalette.line)
            Group {
                if isEditing {
                    editorBody
                } else {
                    readerBody
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task {
            await spaceStore.refreshProfilePreferences(minimumInterval: 10)
        }
        #else
        Group {
            if isEditing {
                editorBody
            } else {
                readerBody
            }
        }
        .background(MoMoPalette.canvas)
        .navigationTitle(isEditing ? String(localized: "编辑偏好文档") : String(localized: "性格与偏好"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isEditing)
        .toolbar {
            if isEditing {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        isEditing = false
                        saveError = nil
                    }
                    .disabled(spaceStore.isSavingPreferences)
                    .accessibilityIdentifier("profile.preferences.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await commitSave() }
                    } label: {
                        if spaceStore.isSavingPreferences {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("保存").fontWeight(.semibold)
                        }
                    }
                    .disabled(spaceStore.isSavingPreferences || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("profile.preferences.save")
                }
            } else {
                ToolbarItem(placement: .primaryAction) {
                    Button("编辑") {
                        draft = documentText
                        saveError = nil
                        isEditing = true
                    }
                    .disabled(spaceStore.isLoadingPreferences && documentText.isEmpty)
                    .accessibilityIdentifier("profile.preferences.edit")
                }
            }
        }
        .task {
            await spaceStore.refreshProfilePreferences(minimumInterval: 10)
        }
        #endif
    }

    #if os(macOS)
    private var macPreferencesHeader: some View {
        HStack(spacing: 10) {
            if isEditing {
                Button {
                    isEditing = false
                    saveError = nil
                } label: {
                    Text("取消")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(MoMoPalette.ink)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(MoMoPalette.sheetPill, in: Capsule())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.escape, modifiers: [])
                .disabled(spaceStore.isSavingPreferences)
                .accessibilityIdentifier("profile.preferences.cancel")
            } else if let onBack {
                MacProfileBackButton(accessibilityID: "profile.preferences.back", action: onBack)
            }

            Text(isEditing ? String(localized: "编辑偏好文档") : String(localized: "性格与偏好"))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(MoMoPalette.ink)

            Spacer()

            if isEditing {
                Button {
                    Task { await commitSave() }
                } label: {
                    Group {
                        if spaceStore.isSavingPreferences {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("保存")
                                .font(.system(size: 13, weight: .semibold))
                        }
                    }
                    .foregroundStyle(MoMoPalette.canvas)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 5)
                    .background(MoMoPalette.ink, in: Capsule())
                }
                .buttonStyle(.plain)
                .keyboardShortcut("s", modifiers: .command)
                .disabled(spaceStore.isSavingPreferences || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("profile.preferences.save")
            } else {
                Button {
                    draft = documentText
                    saveError = nil
                    isEditing = true
                } label: {
                    Text("编辑")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(MoMoPalette.ink)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(MoMoPalette.sheetPill, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(spaceStore.isLoadingPreferences && documentText.isEmpty)
                .accessibilityIdentifier("profile.preferences.edit")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
    #endif

    private var readerBody: some View {
        ScrollView {
            VStack(spacing: 14) {
                if spaceStore.isLoadingPreferences && documentText.isEmpty {
                    ProgressView()
                        .padding(.top, 60)
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            Text("PROACTIVE_PREFERENCES.md")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(MoMoPalette.tertiaryInk)
                            Spacer()
                            Text("自然语言约定")
                                .font(.system(size: 11))
                                .foregroundStyle(MoMoPalette.tertiaryInk)
                        }
                        .padding(.bottom, 10)
                        .overlay(alignment: .bottom) {
                            Rectangle().fill(MoMoPalette.line).frame(height: 0.5)
                        }

                        MarkdownReadingView(
                            markdown: documentText,
                            accessibilityID: "profile.preferences.markdown",
                            lazyBlocks: true
                        )
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 18)
                    .background(MoMoPalette.paper, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(MoMoPalette.line, lineWidth: 0.5)
                    }

                    Button(action: onTalkToAdjust) {
                        HStack(spacing: 8) {
                            Image(systemName: "bubble.left")
                                .font(.system(size: 14, weight: .medium))
                            Text("回对话口头告诉 MoMo 调整")
                                .font(.system(size: 13.5, weight: .medium))
                        }
                        .foregroundStyle(MoMoPalette.ink)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(MoMoPalette.paper, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(MoMoPalette.borderStrong, lineWidth: 0.5)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("profile.preferences.talkToAdjust")
                }

                if let err = spaceStore.preferencesError {
                    Text(err)
                        .font(.footnote)
                        .foregroundStyle(MoMoPalette.failure)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(16)
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        }
    }

    private var editorBody: some View {
        VStack(spacing: 10) {
            TextEditor(text: $draft)
                .font(.system(size: 13.5, design: .monospaced))
                .foregroundStyle(MoMoPalette.ink)
                .scrollContentBackground(.hidden)
                .padding(14)
                .background(MoMoPalette.paper, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(MoMoPalette.borderStrong, lineWidth: 0.5)
                }
                .accessibilityIdentifier("profile.preferences.editor")

            if let saveError {
                Text(saveError)
                    .font(.footnote)
                    .foregroundStyle(MoMoPalette.failure)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Text("PROACTIVE_PREFERENCES.md · Markdown")
                Spacer()
                Text("\(draft.count) 字").monospacedDigit()
            }
            .font(.system(size: 11.5))
            .foregroundStyle(MoMoPalette.tertiaryInk)
            .padding(.horizontal, 4)
        }
        .padding(16)
        .frame(maxWidth: 720)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func commitSave() async {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let ok = await spaceStore.saveProfilePreferences(content: trimmed)
        if ok {
            isEditing = false
            saveError = nil
            onSaved()
        } else {
            saveError = spaceStore.preferencesError ?? String(localized: "保存失败，请检查连接后重试。")
        }
    }
}

#if os(macOS)
private struct MacProfileBackButton: View {
    let accessibilityID: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12.5, weight: .semibold))
                Text("返回")
                    .font(.system(size: 13, weight: .medium))
            }
            .foregroundStyle(MoMoPalette.ink)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(MoMoPalette.sheetPill, in: Capsule())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.escape, modifiers: [])
        .accessibilityLabel("返回 MoMo 主页")
        .accessibilityIdentifier(accessibilityID)
    }
}
#endif
